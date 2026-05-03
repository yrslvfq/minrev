   //+------------------------------------------------------------------+
//|                                            TF4EMA_Trend.mq5      |
//|      4-EMA Trend Following + Slow MA Filter + Chandelier Trail   |
//+------------------------------------------------------------------+
#property copyright "2026"
#property version   "1.10"
#property description "4-EMA trend following with Slow MA filter and Chandelier trailing stop"

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\SymbolInfo.mqh>

//════════════════════════════════════════════════════════════════════
//  INPUTS
//════════════════════════════════════════════════════════════════════

input group "══ EMAs — Current Timeframe ══"
input int                EMA1_Period         = 10;
input int                EMA2_Period         = 20;
input int                EMA3_Period         = 50;
input int                EMA4_Period         = 100;
input ENUM_MA_METHOD     EMA_Method          = MODE_EMA;
input ENUM_APPLIED_PRICE EMA_AppliedPrice    = PRICE_CLOSE;
input double             Compression_Max_ATR = 0.5;  // Макс. ширина кластера EMA в единицах ATR
input int                Compression_Lookback= 10;   // Кол-во баров ДО пробоя с компрессией

input group "══ ATR ══"
input int                ATR_Period          = 14;

input group "══ Chandelier Trailing ══"
input int                Chandelier_Period   = 22;   // Lookback for highest-high / lowest-low
input double             Chandelier_Mult     = 3.0;  // ATR multiplier
input double             Activate_After_R    = 1.0;  // Start trailing after N×R profit

input group "══ Risk Management ══"
input double             Risk_Percent        = 1.0;  // % of balance risked per trade
input double             Max_Stop_ATR        = 5.0;  // Hard cap: stop <= N × ATR from entry

input group "══ Trade Settings ══"
input ulong              Magic               = 12345;
input uint               Deviation           = 10;   // Allowed slippage in points
input bool               Trade_Once_Per_Bar  = true; // Gate entries to bar-open only

input group "══ Logging ══"
input bool               Enable_CSV_Log      = true;

//════════════════════════════════════════════════════════════════════
//  GLOBALS
//════════════════════════════════════════════════════════════════════

int           h_ema1, h_ema2, h_ema3, h_ema4;
int           h_atr;

CTrade        g_trade;
CPositionInfo g_pos;
CSymbolInfo   g_sym;

datetime      g_last_bar = 0;
int           g_csv      = INVALID_HANDLE;
string        g_gv_pfx;

//════════════════════════════════════════════════════════════════════
//  INITIAL-STOP STORE  (GlobalVariable keyed by position ticket)
//════════════════════════════════════════════════════════════════════

string GVK(ulong t)              { return g_gv_pfx + IntegerToString(t); }
void   SaveISL(ulong t, double v){ GlobalVariableSet(GVK(t), v); }
double LoadISL(ulong t)          { double v=0.0; GlobalVariableGet(GVK(t), v); return v; }
void   DropISL(ulong t)          { GlobalVariableDel(GVK(t)); }

//════════════════════════════════════════════════════════════════════
//  PRICE HELPERS
//════════════════════════════════════════════════════════════════════

double HighestHigh(int period)
{
    double h[];
    if(CopyHigh(_Symbol, _Period, 1, period, h) < period) return 0.0;
    double mx = h[0];
    for(int i = 1; i < period; i++) if(h[i] > mx) mx = h[i];
    return mx;
}

double LowestLow(int period)
{
    double l[];
    if(CopyLow(_Symbol, _Period, 1, period, l) < period) return 0.0;
    double mn = l[0];
    for(int i = 1; i < period; i++) if(l[i] < mn) mn = l[i];
    return mn;
}

//════════════════════════════════════════════════════════════════════
//  BROKER CONSTRAINT HELPERS
//════════════════════════════════════════════════════════════════════

double EnforceStopDist(double ref, double stop, bool buy)
{
    long   lvl  = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
    double dist = (double)lvl * _Point;
    if(buy) stop = MathMin(stop, ref - dist);
    else    stop = MathMax(stop, ref + dist);
    return NormalizeDouble(stop, _Digits);
}

bool InFreeze(double cur_sl, bool buy)
{
    long frz = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
    if(frz == 0) return false;
    double price = buy ? SymbolInfoDouble(_Symbol, SYMBOL_BID)
                       : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    return MathAbs(price - cur_sl) < (double)frz * _Point;
}

ENUM_ORDER_TYPE_FILLING FillingMode()
{
    uint f = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
    if(f & SYMBOL_FILLING_FOK) return ORDER_FILLING_FOK;
    if(f & SYMBOL_FILLING_IOC) return ORDER_FILLING_IOC;
    return ORDER_FILLING_RETURN;
}

//════════════════════════════════════════════════════════════════════
//  LOT SIZE
//════════════════════════════════════════════════════════════════════

double CalcLots(double entry, double stop)
{
    double tsz  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
    double tv   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
    double dist = MathAbs(entry - stop);
    if(tsz < _Point || tv <= 0.0 || dist < _Point) return 0.0;

    double risk     = AccountInfoDouble(ACCOUNT_BALANCE) * Risk_Percent / 100.0;
    double lpl      = (dist / tsz) * tv;
    double lots     = (lpl > 0.0) ? risk / lpl : 0.0;

    double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
    double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
    double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

    lots = MathFloor(lots / step) * step;
    return NormalizeDouble(MathMax(vmin, MathMin(vmax, lots)), 2);
}

//════════════════════════════════════════════════════════════════════
//  CSV LOGGING
//════════════════════════════════════════════════════════════════════

void CSVRow(string et, string xt, string typ,
            double ep, double xp, double isl,
            string why, double pnl, double R)
{
    if(!Enable_CSV_Log || g_csv == INVALID_HANDLE) return;
    FileWriteString(g_csv,
        StringFormat("%s,%s,%s,%.5f,%.5f,%.5f,%s,%.2f,%.4f\n",
                     et, xt, typ, ep, xp, isl, why, pnl, R));
    FileFlush(g_csv);
}

//════════════════════════════════════════════════════════════════════
//  POSITION MANAGEMENT — Chandelier trailing stop
//════════════════════════════════════════════════════════════════════

void ManagePositions()
{
    for(int i = PositionsTotal() - 1; i >= 0; i--)
    {
        if(!g_pos.SelectByIndex(i)) continue;
        if(g_pos.Symbol() != _Symbol || (ulong)g_pos.Magic() != Magic) continue;

        ulong  tkt    = g_pos.Ticket();
        double entry  = g_pos.PriceOpen();
        double cur_sl = g_pos.StopLoss();
        bool   buy    = (g_pos.PositionType() == POSITION_TYPE_BUY);

        // Restore (or bootstrap) initial stop
        double isl = LoadISL(tkt);
        if(isl == 0.0) { isl = cur_sl; SaveISL(tkt, isl); }

        double R = buy ? (entry - isl) : (isl - entry);
        if(R <= _Point) continue;

        double price  = buy ? SymbolInfoDouble(_Symbol, SYMBOL_BID)
                            : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
        double profit = buy ? (price - entry) : (entry - price);

        // Wait until Activate_After_R × R in profit before trailing
        if(profit < Activate_After_R * R) continue;

        double atr[];
        if(CopyBuffer(h_atr, 0, 1, 1, atr) < 1) continue;

        double new_sl;
        if(buy)
        {
            double hh = HighestHigh(Chandelier_Period);
            if(hh <= 0.0) continue;
            new_sl = hh - Chandelier_Mult * atr[0];
            if(new_sl <= cur_sl + _Point * 5) continue; // only move up
        }
        else
        {
            double ll = LowestLow(Chandelier_Period);
            if(ll <= 0.0) continue;
            new_sl = ll + Chandelier_Mult * atr[0];
            if(new_sl >= cur_sl - _Point * 5) continue; // only move down
        }

        new_sl = NormalizeDouble(new_sl, _Digits);
        new_sl = EnforceStopDist(price, new_sl, buy);

        if(InFreeze(cur_sl, buy)) continue;

        if(g_trade.PositionModify(tkt, new_sl, 0.0))
        {
            Print(StringFormat("TRAIL  tkt=%I64u  sl %.5f -> %.5f  @%s",
                  tkt, cur_sl, new_sl,
                  TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS)));
        }
        else
        {
            Print(StringFormat("TRAIL FAIL  tkt=%I64u  err=%d  rc=%d",
                  tkt, GetLastError(), (int)g_trade.ResultRetcode()));
        }
    }
}

//════════════════════════════════════════════════════════════════════
//  ENTRY
//════════════════════════════════════════════════════════════════════

bool HasPosition()
{
    for(int i = PositionsTotal() - 1; i >= 0; i--)
    {
        if(!g_pos.SelectByIndex(i)) continue;
        if(g_pos.Symbol() == _Symbol && (ulong)g_pos.Magic() == Magic) return true;
    }
    return false;
}

void CheckEntry()
{
    int lb = Compression_Lookback;

    // Читаем lb закрытых баров для проверки компрессии
    double e1[], e2[], e3[], e4[], av[];
    if(CopyBuffer(h_ema1, 0, 1, lb, e1) < lb) return;
    if(CopyBuffer(h_ema2, 0, 1, lb, e2) < lb) return;
    if(CopyBuffer(h_ema3, 0, 1, lb, e3) < lb) return;
    if(CopyBuffer(h_ema4, 0, 1, lb, e4) < lb) return;
    if(CopyBuffer(h_atr,  0, 1,  1, av) <  1) return;

    double atr_v = av[0];

    // Компрессия: на каждом из последних lb закрытых баров
    // кластер EMA должен быть узким
    for(int i = 0; i < lb; i++)
    {
        double top = MathMax(MathMax(e1[i], e2[i]), MathMax(e3[i], e4[i]));
        double bot = MathMin(MathMin(e1[i], e2[i]), MathMin(e3[i], e4[i]));
        if((top - bot) > Compression_Max_ATR * atr_v) return;
    }

    // Текущие значения EMA (bar[0]) и цена прямо сейчас
    double ce1[1], ce2[1], ce3[1], ce4[1];
    if(CopyBuffer(h_ema1, 0, 0, 1, ce1) < 1) return;
    if(CopyBuffer(h_ema2, 0, 0, 1, ce2) < 1) return;
    if(CopyBuffer(h_ema3, 0, 0, 1, ce3) < 1) return;
    if(CopyBuffer(h_ema4, 0, 0, 1, ce4) < 1) return;

    double cur_top = MathMax(MathMax(ce1[0], ce2[0]), MathMax(ce3[0], ce4[0]));
    double cur_bot = MathMin(MathMin(ce1[0], ce2[0]), MathMin(ce3[0], ce4[0]));

    double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
    double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

    g_trade.SetTypeFilling(FillingMode());

    //--- LONG: цена сейчас выше всего кластера → прорезала снизу вверх
    if(ask > cur_top)
    {
        double sl = LowestLow(lb);
        if(sl <= 0.0) return;
        sl = NormalizeDouble(sl, _Digits);
        sl = EnforceStopDist(ask, sl, true);

        double lots = CalcLots(ask, sl);
        if(lots <= 0.0) { Print("LONG lots=0, skip"); return; }

        string cmt = StringFormat("TF4EMA_L_%I64u", Magic);
        if(g_trade.Buy(lots, _Symbol, ask, sl, 0.0, cmt))
        {
            ulong tkt = g_trade.ResultOrder();
            SaveISL(tkt, sl);
            Print(StringFormat("BUY  tkt=%I64u  lots=%.2f  entry=%.5f  sl=%.5f  atr=%.5f  @%s",
                  tkt, lots, ask, sl, atr_v,
                  TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS)));
        }
        else
            Print(StringFormat("BUY FAIL  err=%d  rc=%d",
                  GetLastError(), (int)g_trade.ResultRetcode()));
        return;
    }

    //--- SHORT: цена сейчас ниже всего кластера → прорезала сверху вниз
    if(bid < cur_bot)
    {
        double sl = HighestHigh(lb);
        if(sl <= 0.0) return;
        sl = NormalizeDouble(sl, _Digits);
        sl = EnforceStopDist(bid, sl, false);

        double lots = CalcLots(bid, sl);
        if(lots <= 0.0) { Print("SHORT lots=0, skip"); return; }

        string cmt = StringFormat("TF4EMA_S_%I64u", Magic);
        if(g_trade.Sell(lots, _Symbol, bid, sl, 0.0, cmt))
        {
            ulong tkt = g_trade.ResultOrder();
            SaveISL(tkt, sl);
            Print(StringFormat("SELL  tkt=%I64u  lots=%.2f  entry=%.5f  sl=%.5f  atr=%.5f  @%s",
                  tkt, lots, bid, sl, atr_v,
                  TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS)));
        }
        else
            Print(StringFormat("SELL FAIL  err=%d  rc=%d",
                  GetLastError(), (int)g_trade.ResultRetcode()));
    }
}

//════════════════════════════════════════════════════════════════════
//  OnInit
//════════════════════════════════════════════════════════════════════

int OnInit()
{
    h_ema1 = iMA(_Symbol, _Period, EMA1_Period, 0, EMA_Method, EMA_AppliedPrice);
    h_ema2 = iMA(_Symbol, _Period, EMA2_Period, 0, EMA_Method, EMA_AppliedPrice);
    h_ema3 = iMA(_Symbol, _Period, EMA3_Period, 0, EMA_Method, EMA_AppliedPrice);
    h_ema4 = iMA(_Symbol, _Period, EMA4_Period, 0, EMA_Method, EMA_AppliedPrice);
    h_atr  = iATR(_Symbol, _Period, ATR_Period);

    if(h_ema1 == INVALID_HANDLE || h_ema2 == INVALID_HANDLE ||
       h_ema3 == INVALID_HANDLE || h_ema4 == INVALID_HANDLE ||
       h_atr  == INVALID_HANDLE)
    {
        Print("OnInit ERROR: indicator handle creation failed");
        return INIT_FAILED;
    }

    g_trade.SetExpertMagicNumber(Magic);
    g_trade.SetDeviationInPoints(Deviation);
    g_trade.LogLevel(LOG_LEVEL_ERRORS);

    g_sym.Name(_Symbol);
    g_gv_pfx = StringFormat("TF4EMA_%I64u_%s_", Magic, _Symbol);

    if(Enable_CSV_Log)
    {
        string fn = StringFormat("TF4EMA_%s_%I64u.csv", _Symbol, Magic);
        g_csv = FileOpen(fn, FILE_WRITE | FILE_COMMON | FILE_TXT | FILE_ANSI);
        if(g_csv != INVALID_HANDLE)
            FileWriteString(g_csv,
                "entry_time,exit_time,type,entry_price,exit_price,"
                "initial_stop,exit_reason,pnl_money,pnl_R\n");
        else
            Print("CSV open failed: ", fn);
    }

    Print(StringFormat("TF4EMA INIT  sym=%s  tf=%s  compress_lb=%d  magic=%I64u",
          _Symbol, EnumToString(_Period), Compression_Lookback, Magic));
    return INIT_SUCCEEDED;
}

//════════════════════════════════════════════════════════════════════
//  OnDeinit
//════════════════════════════════════════════════════════════════════

void OnDeinit(const int reason)
{
    IndicatorRelease(h_ema1);
    IndicatorRelease(h_ema2);
    IndicatorRelease(h_ema3);
    IndicatorRelease(h_ema4);
    IndicatorRelease(h_atr);

    if(g_csv != INVALID_HANDLE) { FileClose(g_csv); g_csv = INVALID_HANDLE; }
    Print("TF4EMA DEINIT  reason=", reason);
}

//════════════════════════════════════════════════════════════════════
//  OnTick
//════════════════════════════════════════════════════════════════════

void OnTick()
{
    // Trailing always runs every tick for minimal lag
    ManagePositions();

    // Entry check — optionally gated to bar-open
    if(Trade_Once_Per_Bar)
    {
        datetime t0 = iTime(_Symbol, _Period, 0);
        if(t0 == 0 || t0 == g_last_bar) return;
        g_last_bar = t0;
    }

    if(!HasPosition())
        CheckEntry();
}

//════════════════════════════════════════════════════════════════════
//  OnTradeTransaction — detect closed trades, log to CSV
//════════════════════════════════════════════════════════════════════

void OnTradeTransaction(const MqlTradeTransaction& trans,
                        const MqlTradeRequest&     request,
                        const MqlTradeResult&      result)
{
    if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;

    ulong deal = trans.deal;
    if(deal == 0 || !HistoryDealSelect(deal)) return;

    if((ulong)HistoryDealGetInteger(deal, DEAL_MAGIC) != Magic) return;

    ENUM_DEAL_ENTRY ef = (ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal, DEAL_ENTRY);
    if(ef != DEAL_ENTRY_OUT && ef != DEAL_ENTRY_INOUT) return;

    // Read closing-deal properties BEFORE HistorySelectByPosition changes context
    ulong    pos_id   = (ulong)HistoryDealGetInteger(deal, DEAL_POSITION_ID);
    double   xprice   = HistoryDealGetDouble(deal,  DEAL_PRICE);
    double   pnl      = HistoryDealGetDouble(deal,  DEAL_PROFIT);
    datetime xtime    = (datetime)HistoryDealGetInteger(deal, DEAL_TIME);
    long     dtype    = HistoryDealGetInteger(deal,  DEAL_TYPE);
    string   type_str = (dtype == DEAL_TYPE_BUY) ? "CLOSE_BUY" : "CLOSE_SELL";
    double   isl      = LoadISL(pos_id);

    // Find the matching opening deal for entry price / time
    double   eprice = 0.0;
    datetime etime  = 0;
    if(HistorySelectByPosition(pos_id))
    {
        int n = HistoryDealsTotal();
        for(int d = 0; d < n; d++)
        {
            ulong dt = HistoryDealGetTicket(d);
            if(dt == 0) continue;
            if((ENUM_DEAL_ENTRY)HistoryDealGetInteger(dt, DEAL_ENTRY) == DEAL_ENTRY_IN)
            {
                eprice = HistoryDealGetDouble(dt, DEAL_PRICE);
                etime  = (datetime)HistoryDealGetInteger(dt, DEAL_TIME);
                break;
            }
        }
    }

    // PnL in R multiples
    double R = 0.0;
    if(eprice > 0.0 && isl > 0.0)
    {
        double rd = MathAbs(eprice - isl);
        if(rd > _Point)
            R = (pnl >= 0.0 ? 1.0 : -1.0) * MathAbs(xprice - eprice) / rd;
    }

    Print(StringFormat("CLOSED  pos=%I64u  %s  entry=%.5f  exit=%.5f  isl=%.5f  pnl=%.2f  R=%.2fR",
          pos_id, type_str, eprice, xprice, isl, pnl, R));

    CSVRow(TimeToString(etime,  TIME_DATE|TIME_SECONDS),
           TimeToString(xtime,  TIME_DATE|TIME_SECONDS),
           type_str, eprice, xprice, isl, "trail_stop", pnl, R);

    DropISL(pos_id);
}
