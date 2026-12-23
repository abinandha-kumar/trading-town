//+------------------------------------------------------------------+
//| ScalpingBreakoutEA_MASTER_OPTIMIZER.mq5                          |
//| Master configurable build of the ORIGINAL "1st ver of 90%" EA    |
//| (ScalpingBreakoutEA_Fixed5 v1.05).                               |
//|                                                                  |
//| CORE (never replaced): recent swing high/low -> Buy Stop / Sell  |
//| Stop breakout orders -> original SL/TP + original trailing.      |
//|                                                                  |
//| ea_mode:                                                         |
//|  MODE_0_ORIGINAL        exact original. Every added module and   |
//|                         selector below is IGNORED.               |
//|  MODE_1_FILTERS         + ATR filter, breakout quality           |
//|  MODE_2_EXEC_PROTECTION + spread/execution buffers, pending-order|
//|                           control (refresh/replace/max distance) |
//|  MODE_3_TREND_REGIME    + trend filter, regime filter            |
//|  MODE_4_ALL             all of the above                         |
//|  Modes 1-4 also unlock the exit / trailing / risk selectors      |
//|  (defaults of those selectors = original behavior).              |
//|  Original news / RSI / MA filters keep working in every mode.    |
//|                                                                  |
//| Original behavior kept on purpose (even the odd parts):          |
//|  - swing scan includes the just-opened bar 0 in its window       |
//|  - pending orders are NOT refreshed (only expire / fill)         |
//|  - original lot formula (floors to minimum lot)                  |
//|  - original trailing (no normalisation, trigger/_Point compare)  |
//|  - time filter quirk: start_h > end_h => always allowed          |
//|  - news filter is a stub that always returns false               |
//|                                                                  |
//| All new modules only read CLOSED bars (shift >= 1): no look-ahead|
//+------------------------------------------------------------------+
#property copyright "Master optimizer build of Fixed5"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\OrderInfo.mqh>

CTrade        trade;
CPositionInfo pos;
COrderInfo    order;

//--- enums
enum ENUM_EA_MODE   { MODE_0_ORIGINAL = 0, MODE_1_FILTERS = 1, MODE_2_EXEC_PROTECTION = 2,
                      MODE_3_TREND_REGIME = 3, MODE_4_ALL = 4 };
enum ENUM_SL_MODE   { SL_MODE_FIXED = 0, SL_MODE_ATR = 1 };
enum ENUM_TP_MODE   { TP_MODE_FIXED = 0, TP_MODE_ATR = 1 };
enum ENUM_EXIT_MODE { EXIT_MODE_ORIGINAL = 0, EXIT_MODE_FIXED_TP_SL = 1,
                      EXIT_MODE_ATR = 2, EXIT_MODE_TRAILING_ONLY = 3 };
enum ENUM_TRAIL_MODE{ TRAIL_MODE_OFF = 0, TRAIL_MODE_ORIGINAL = 1, TRAIL_MODE_FIXED = 2,
                      TRAIL_MODE_ATR = 3, TRAIL_MODE_R = 4 };
enum ENUM_RISK_MODE { RISK_MODE_ORIGINAL = 0, RISK_MODE_FIXED_LOT = 1, RISK_MODE_PERCENT_RISK = 2 };
enum ENUM_FILL_MODE { FILL_FOK = 0, FILL_IOC = 1, FILL_RETURN = 2, FILL_BY_SYMBOL = 3 };

//===================================================================
// INPUTS
//===================================================================
input group "=== 00 Run control ==="
input ENUM_EA_MODE ea_mode          = MODE_0_ORIGINAL;
input string       config_id        = "BASELINE_000";   // used in log file names
input bool         enable_logging   = true;             // trade/equity/summary CSV (Common\Files\EA_OPT)
input bool         verbose_prints   = false;

input group "=== 01 Original core (defaults = original EA) ==="
input double risk_percent         = 1.0;
input int    TP_points            = 200;
input int    SL_points            = 200;
input int    TSL_trigger_points   = 15;
input int    TSL_points           = 10;
input ENUM_TIMEFRAMES timeframe   = PERIOD_M5;
input int    magic_number         = 12345;
input string comment_str          = "Scalping Robot";
input double max_lots             = 1.0;
input int    max_deviation_points = 10;
input ENUM_FILL_MODE fill_mode    = FILL_FOK;           // original = FOK (forced in MODE_0)

input group "=== 02 Original order control ==="
input int    max_pending_orders          = 2;
input int    swing_search_bars           = 10;
input double min_order_distance_points   = 50;

input group "=== 03 Original time filter (0 = inactive, 1..23 = hour) ==="
input bool   enable_time_filter  = true;
input int    start_h             = 0;
input int    end_h               = 0;

input group "=== 04 Original order settings ==="
input int    bars_lookback          = 3;
input int    order_distance_points  = 10;
input int    expiration_bars        = 100;

input group "=== 05 Original filters ==="
input bool   enable_news_filter     = false;           // stub (always false), as in original
input string news_keywords          = "NFP,ECB,FOMC,BOJ";
input int    news_buffer_minutes    = 30;
input string currencies             = "USD,EUR,GBP,JPY";
input bool   enable_rsi_filter      = false;
input ENUM_TIMEFRAMES rsi_tf        = PERIOD_H1;
input int    rsi_period             = 14;
input double rsi_upper              = 80.0;
input double rsi_lower              = 20.0;
input bool   enable_ma_filter       = false;
input ENUM_TIMEFRAMES ma_tf         = PERIOD_H4;
input int    ma_period              = 200;
input double ma_threshold_percent   = 5.0;

input group "=== 10 TREND module (MODE 3/4). Defaults are permissive ==="
input bool   enable_trend_filter    = false;
input ENUM_TIMEFRAMES trend_tf      = PERIOD_H1;
input bool   trend_directional      = false;  // true: buys only in uptrend, sells only in downtrend
input int    adx_period             = 14;
input double min_adx                = 0.0;
input double max_adx                = 0.0;    // 0 = no upper limit
input double min_di_gap             = 0.0;    // |DI+ - DI-|
input int    fast_ema_period        = 20;
input int    slow_ema_period        = 50;
input double min_ema_slope_atr      = 0.0;    // |fastEMA[1]-fastEMA[1+L]| / ATR
input int    slope_lookback_bars    = 5;      // L
input int    trend_confirm_bars     = 1;      // fast-vs-slow EMA ordering must agree over N closed bars
input int    cross_lookback_bars    = 20;
input int    max_ema_crosses        = 99;
input double max_extension_atr      = 0.0;    // |close[1]-fastEMA| / ATR ; 0 = off

input group "=== 11 ATR / VOLATILITY module (MODE 1/4 filter; exit selectors MODE 1-4) ==="
input bool   enable_atr_filter      = false;
input ENUM_TIMEFRAMES atr_tf        = PERIOD_CURRENT;  // CURRENT = use 'timeframe'
input int    atr_period             = 14;
input int    atr_baseline_period    = 50;
input double min_atr_ratio          = 0.0;    // ATR[1] / mean(ATR over baseline) ; 0 = off
input double max_atr_ratio          = 0.0;    // 0 = off
input ENUM_SL_MODE sl_mode          = SL_MODE_FIXED;
input ENUM_TP_MODE tp_mode          = TP_MODE_FIXED;
input bool   enable_atr_sl          = false;
input double atr_sl_multiplier      = 1.5;
input double atr_sl_min_points      = 100;
input double atr_sl_max_points      = 400;    // 0 = no max
input bool   enable_atr_tp          = false;
input double atr_tp_multiplier      = 1.5;
input double atr_tp_min_points      = 100;
input double atr_tp_max_points      = 400;    // 0 = no max

input group "=== 12 BREAKOUT QUALITY module (MODE 1/4) - judged on last CLOSED bar ==="
input bool   enable_breakout_quality     = false;
input double breakout_buffer_points      = 0;     // extra distance added to entry
input double minimum_breakout_body_atr   = 0.0;   // |close-open| / ATR of bar[1]
input double minimum_close_location      = 0.0;   // 0..1, close position toward breakout side
input double minimum_breakout_range_atr  = 0.0;   // (high-low) / ATR of bar[1]
input bool   require_close_beyond_swing  = false; // buy: close[1] > swing high ; sell: close[1] < swing low
input bool   require_body_direction      = false; // buy: bar[1] bullish ; sell: bar[1] bearish
input bool   enable_compression_filter   = false;
input int    compression_lookback        = 6;
input double max_prebreakout_range_atr   = 3.0;   // range of last N bars / ATR must be <= this

input group "=== 13 REGIME module (MODE 3/4) ==="
input bool   enable_regime_filter        = false;
input int    regime_lookback             = 20;
input double minimum_efficiency_ratio    = 0.0;   // |net move| / path length
input double maximum_efficiency_ratio    = 1.0;
input double maximum_recent_range_compression = 1.0; // block if 1 - (recent range / previous range) > this
input double minimum_trend_persistence   = 0.0;   // share of bars moving with the net direction
input int    maximum_ema_crosses         = 99;

input group "=== 14 SPREAD / EXECUTION module (MODE 2/4) ==="
input bool   enable_spread_filter        = false;
input int    max_spread_points           = 0;     // 0 = off
input double max_spread_atr_ratio        = 0.0;   // spread / ATR ; 0 = off
input double spread_buffer_points        = 0;     // extra entry distance while spread filter is on
input bool   enable_execution_buffer     = false;
input double execution_buffer_points     = 0;     // min gap between price and stop entry

input group "=== 15 PENDING ORDER CONTROL (MODE 2/4) ==="
input bool   one_order_per_direction     = true;
input bool   allow_buy_stop              = true;
input bool   allow_sell_stop             = true;
input bool   refresh_pending_orders      = false; // delete pending if swing-derived entry moved
input int    refresh_threshold_points    = 20;
input bool   replace_old_pending_order   = false; // delete pending older than max_pending_age_bars
input int    max_pending_age_bars        = 20;
input double maximum_order_distance_points = 0;   // 0 = off
input bool   cancel_pending_on_block     = false; // new filters also delete existing pendings

input group "=== 16 EXIT / TRAILING selectors (MODE 1-4) ==="
input ENUM_EXIT_MODE  exit_mode          = EXIT_MODE_ORIGINAL;
input ENUM_TRAIL_MODE trail_mode         = TRAIL_MODE_ORIGINAL;
input int    trail_fixed_trigger_points  = 15;
input int    trail_fixed_distance_points = 10;
input int    trail_step_points           = 1;
input double trail_start_atr             = 1.0;
input double trail_distance_atr          = 1.0;
input double breakeven_R                 = 0.0;   // 0 = off
input double trail_start_R               = 1.0;
input double trail_distance_R            = 0.5;

input group "=== 17 RISK selectors (MODE 1-4) ==="
input ENUM_RISK_MODE risk_mode           = RISK_MODE_ORIGINAL;
input double fixed_lot                   = 0.01;
input double minimum_lot                 = 0.0;   // PERCENT_RISK: skip trade if lots would be below this (0 = symbol min)

//===================================================================
// GLOBALS
//===================================================================
int      rsi_handle = INVALID_HANDLE, ma_handle = INVALID_HANDLE;
int      h_atr = INVALID_HANDLE, h_adx = INVALID_HANDLE, h_ef = INVALID_HANDLE, h_es = INVALID_HANDLE;
double   order_distance_point = 0;
datetime last_bar_time = 0;

// effective (mode-gated) settings
bool g_nonorig, g_atr_filter, g_bq, g_trend, g_regime, g_spread, g_execbuf, g_pendctl;
bool g_slATR, g_tpATR, g_norm, g_need_feat, g_log_on;
ENUM_EXIT_MODE  g_exit;
ENUM_TRAIL_MODE g_trail;
ENUM_RISK_MODE  g_risk;
ENUM_TIMEFRAMES g_atf, g_ttf;
double g_extra_entry_pts = 0;

// counters (written to summary)
int g_blk_atr=0, g_blk_spread=0, g_blk_trend=0, g_blk_regime=0, g_blk_bq=0, g_blk_exec=0,
    g_blk_dist=0, g_blk_risk=0, g_blk_origfilter=0, g_orders_buy=0, g_orders_sell=0, g_refreshed=0;

struct Feat
{
   bool   atr_ok;   double atr_pts, atr_ratio;
   bool   trend_ok; double adx, dip, dim, ef, es, slope_atr, ext_atr; int crosses, confirm_sign;
   bool   reg_ok;   double er, persist, range_ratio; int reg_crosses;
};
Feat F;

struct TradeInfo
{
   ulong    id;          // pending order ticket
   ulong    pos_id;      // position identifier once filled
   bool     filled;
   int      dir;         // +1 buy, -1 sell
   datetime t_place, t_open;
   double   entry, sl, tp, lots, r_dist, risk_money, open_price;
   double   spread_pts, atr_pts, adx, dip, dim, ef, es, slope, swing, dist_trigger;
   double   mfe, mae;
   string   reason;
};
TradeInfo g_tr[];

int      h_trades = INVALID_HANDLE, h_equity = INVALID_HANDLE;
datetime g_eq_bar = 0;
double   g_bar_min_eq = 0, g_bar_max_eq = 0;
int      g_eq_lines = 0;

//===================================================================
// SMALL HELPERS
//===================================================================
string Dbl(double v, int d = 5) { return DoubleToString(v, d); }
string Ts(datetime t)           { return TimeToString(t, TIME_DATE | TIME_SECONDS); }

double ClampPts(double v, double lo, double hi)
{
   if(lo > 0 && v < lo) v = lo;
   if(hi > 0 && v > hi) v = hi;
   return v;
}

double NormVolDown(double lots)
{
   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double max_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0) return 0.0;
   if(lots > max_lot) lots = max_lot;
   double v = MathFloor((lots + 1e-12) / step) * step;
   if(v < min_lot) return 0.0;
   int dg = 0;
   if(step < 1.0) dg = (int)MathCeil(-MathLog10(step));
   return NormalizeDouble(v, dg);
}

double CurrentSpreadPoints()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid <= 0 || ask <= 0 || _Point <= 0) return 0.0;
   return (ask - bid) / _Point;
}

//===================================================================
// LOGGING
//===================================================================
void LogLine(int h, string s)
{
   if(h != INVALID_HANDLE) FileWriteString(h, s + "\r\n");
}

void OpenLogs()
{
   if(!g_log_on) return;
   string base = "EA_OPT\\" + config_id;
   h_trades = FileOpen(base + "_trades.csv", FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
   h_equity = FileOpen(base + "_equity.csv", FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
   if(h_trades == INVALID_HANDLE || h_equity == INVALID_HANDLE)
   {
      Print("LOG: could not open log files, logging disabled. err=", GetLastError());
      if(h_trades != INVALID_HANDLE) FileClose(h_trades);
      if(h_equity != INVALID_HANDLE) FileClose(h_equity);
      h_trades = h_equity = INVALID_HANDLE;
      g_log_on = false;
      return;
   }
   LogLine(h_trades, "config,t_place,t_open,t_close,dir,lots,entry_planned,open_price,exit_price,sl,tp,"
                     "spread_pts,atr_pts,adx,di_plus,di_minus,ema_fast,ema_slow,ema_slope_atr,swing_level,"
                     "dist_to_trigger_pts,reason_entry,reason_exit,net_profit,risk_money,R_price,R_money,mfe_pts,mae_pts");
   LogLine(h_equity, "time,balance,equity,min_equity_in_bar,max_equity_in_bar");
}

void CloseLogs()
{
   if(h_trades != INVALID_HANDLE) { FileClose(h_trades); h_trades = INVALID_HANDLE; }
   if(h_equity != INVALID_HANDLE) { FileClose(h_equity); h_equity = INVALID_HANDLE; }
}

void TrackEquity()
{
   if(!g_log_on || h_equity == INVALID_HANDLE) return;
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(g_bar_min_eq == 0 || eq < g_bar_min_eq) g_bar_min_eq = eq;
   if(eq > g_bar_max_eq) g_bar_max_eq = eq;
   datetime bt = iTime(_Symbol, timeframe, 0);
   if(bt != g_eq_bar)
   {
      if(g_eq_bar != 0)
      {
         LogLine(h_equity, Ts(g_eq_bar) + "," + Dbl(AccountInfoDouble(ACCOUNT_BALANCE), 2) + "," +
                           Dbl(eq, 2) + "," + Dbl(g_bar_min_eq, 2) + "," + Dbl(g_bar_max_eq, 2));
         if(++g_eq_lines % 1000 == 0) FileFlush(h_equity);
      }
      g_eq_bar = bt;
      g_bar_min_eq = eq;
      g_bar_max_eq = eq;
   }
}

int FindTrByOrder(ulong id) { for(int i = 0; i < ArraySize(g_tr); i++) if(g_tr[i].id == id) return i; return -1; }
int FindTrByPos(ulong pid)  { for(int i = 0; i < ArraySize(g_tr); i++) if(g_tr[i].filled && g_tr[i].pos_id == pid) return i; return -1; }

void RemoveTr(int idx)
{
   int n = ArraySize(g_tr);
   if(idx < 0 || idx >= n) return;
   for(int i = idx; i < n - 1; i++) g_tr[i] = g_tr[i + 1];
   ArrayResize(g_tr, n - 1);
}

void CleanupTrackers()
{
   for(int i = ArraySize(g_tr) - 1; i >= 0; i--)
   {
      if(g_tr[i].filled) continue;
      if(TimeCurrent() - g_tr[i].t_place < PeriodSeconds(timeframe)) continue;
      if(!OrderSelect(g_tr[i].id)) RemoveTr(i);   // pending gone (expired/deleted)
   }
}

string ExitReasonText(ulong deal, double profit)
{
   long r = HistoryDealGetInteger(deal, DEAL_REASON);
   if(r == DEAL_REASON_TP) return "TP";
   if(r == DEAL_REASON_SL) return (profit > 0 ? "SL_TRAIL" : "SL");
   if(r == DEAL_REASON_SO) return "STOPOUT";
   if(r == DEAL_REASON_EXPERT) return "EXPERT";
   if(r == DEAL_REASON_CLIENT) return "MANUAL";
   return "OTHER" + IntegerToString((int)r);
}

void UpdateExcursions()
{
   if(!g_log_on) return;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID), ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Symbol() != _Symbol || pos.Magic() != magic_number) continue;
      int k = FindTrByPos((ulong)pos.Identifier());
      if(k < 0) continue;
      double fav = (pos.PositionType() == POSITION_TYPE_BUY) ? bid - pos.PriceOpen() : pos.PriceOpen() - ask;
      if(fav > g_tr[k].mfe) g_tr[k].mfe = fav;
      if(fav < g_tr[k].mae) g_tr[k].mae = fav;
   }
}

//===================================================================
// FEATURES (closed bars only) - used by modules AND by the trade log
//===================================================================
int CountCrosses(const double &ef[], const double &es[], int cnt)
{
   int c = 0;
   for(int i = 0; i < cnt; i++)
   {
      double d0 = ef[i] - es[i], d1 = ef[i + 1] - es[i + 1];
      if(d0 * d1 < 0.0) c++;
   }
   return c;
}

void ComputeFeatures()
{
   ZeroMemory(F);

   // ATR + ratio to its own baseline
   if(h_atr != INVALID_HANDLE)
   {
      int nb = MathMax(2, atr_baseline_period);
      double a[]; ArraySetAsSeries(a, true);
      int got = CopyBuffer(h_atr, 0, 1, nb + 1, a);
      if(got >= 2)
      {
         double s = 0; for(int i = 1; i < got; i++) s += a[i];
         double base = s / (got - 1);
         F.atr_pts   = a[0] / _Point;
         F.atr_ratio = (base > 0) ? a[0] / base : 0;
         F.atr_ok    = true;
      }
   }

   // Trend: ADX/DI + EMAs on trend timeframe
   if(h_adx != INVALID_HANDLE && h_ef != INVALID_HANDLE && h_es != INVALID_HANDLE)
   {
      double adx[], dip[], dim[];
      ArraySetAsSeries(adx, true); ArraySetAsSeries(dip, true); ArraySetAsSeries(dim, true);
      bool okd = (CopyBuffer(h_adx, 0, 1, 1, adx) == 1 && CopyBuffer(h_adx, 1, 1, 1, dip) == 1 &&
                  CopyBuffer(h_adx, 2, 1, 1, dim) == 1);
      int n = MathMax(MathMax(slope_lookback_bars, cross_lookback_bars),
                      MathMax(trend_confirm_bars, regime_lookback)) + 2;
      double ef[], es[]; ArraySetAsSeries(ef, true); ArraySetAsSeries(es, true);
      bool oke = (CopyBuffer(h_ef, 0, 1, n, ef) == n && CopyBuffer(h_es, 0, 1, n, es) == n);
      if(okd && oke)
      {
         F.adx = adx[0]; F.dip = dip[0]; F.dim = dim[0];
         F.ef = ef[0];   F.es = es[0];
         double ap = F.atr_pts * _Point;
         int L = MathMin(MathMax(1, slope_lookback_bars), n - 1);
         F.slope_atr = (ap > 0) ? (ef[0] - ef[L]) / ap : 0;
         F.ext_atr   = (ap > 0) ? MathAbs(iClose(_Symbol, g_ttf, 1) - ef[0]) / ap : 0;
         F.crosses     = CountCrosses(ef, es, MathMin(cross_lookback_bars, n - 1));
         F.reg_crosses = CountCrosses(ef, es, MathMin(regime_lookback, n - 1));
         int m = MathMax(1, trend_confirm_bars), sgn = 0; bool same = true;
         for(int i = 0; i < m; i++)
         {
            double d = ef[i] - es[i];
            int s2 = (d > 0) ? 1 : ((d < 0) ? -1 : 0);
            if(i == 0) sgn = s2; else if(s2 != sgn) same = false;
         }
         F.confirm_sign = same ? sgn : 0;
         F.trend_ok = true;
      }
   }

   // Regime: efficiency ratio, persistence, range compression (trading timeframe)
   if(g_regime || g_log_on)
   {
      int L = MathMax(3, regime_lookback);
      double cl[], hi[], lo[];
      ArraySetAsSeries(cl, true); ArraySetAsSeries(hi, true); ArraySetAsSeries(lo, true);
      int got = CopyClose(_Symbol, timeframe, 1, 2 * L + 1, cl);
      if(got >= 2 * L + 1 && CopyHigh(_Symbol, timeframe, 1, 2 * L, hi) == 2 * L &&
         CopyLow(_Symbol, timeframe, 1, 2 * L, lo) == 2 * L)
      {
         double path = 0; int up = 0, dn = 0;
         for(int i = 0; i < L; i++)
         {
            double d = cl[i] - cl[i + 1];
            path += MathAbs(d);
            if(d > 0) up++; else if(d < 0) dn++;
         }
         F.er      = (path > 0) ? MathAbs(cl[0] - cl[L]) / path : 0;
         F.persist = (double)(((cl[0] - cl[L]) > 0) ? up : dn) / L;
         double hr = -DBL_MAX, lr = DBL_MAX, hp = -DBL_MAX, lp = DBL_MAX;
         for(int i = 0; i < L; i++)       { hr = MathMax(hr, hi[i]); lr = MathMin(lr, lo[i]); }
         for(int i = L; i < 2 * L; i++)   { hp = MathMax(hp, hi[i]); lp = MathMin(lp, lo[i]); }
         F.range_ratio = ((hp - lp) > 0) ? (hr - lr) / (hp - lp) : 1.0;
         F.reg_ok = true;
      }
   }
}

//===================================================================
// MODULE DECISIONS
//===================================================================
bool MarketStateOK(string &why)
{
   why = "";
   if(g_atr_filter && F.atr_ok)
   {
      if(min_atr_ratio > 0 && F.atr_ratio < min_atr_ratio) { why = "ATR_LOW";  g_blk_atr++; return false; }
      if(max_atr_ratio > 0 && F.atr_ratio > max_atr_ratio) { why = "ATR_HIGH"; g_blk_atr++; return false; }
   }
   if(g_spread)
   {
      double sp = CurrentSpreadPoints();
      if(max_spread_points > 0 && sp > max_spread_points) { why = "SPREAD_ABS"; g_blk_spread++; return false; }
      if(max_spread_atr_ratio > 0 && F.atr_ok && F.atr_pts > 0 && sp / F.atr_pts > max_spread_atr_ratio)
      { why = "SPREAD_ATR"; g_blk_spread++; return false; }
   }
   if(g_trend && F.trend_ok)
   {
      if(F.adx < min_adx)                                   { why = "ADX_LOW";   g_blk_trend++; return false; }
      if(max_adx > 0 && F.adx > max_adx)                    { why = "ADX_HIGH";  g_blk_trend++; return false; }
      if(MathAbs(F.dip - F.dim) < min_di_gap)               { why = "DI_GAP";    g_blk_trend++; return false; }
      if(MathAbs(F.slope_atr) < min_ema_slope_atr)          { why = "EMA_SLOPE"; g_blk_trend++; return false; }
      if(trend_confirm_bars > 1 && F.confirm_sign == 0)     { why = "CONFIRM";   g_blk_trend++; return false; }
      if(F.crosses > max_ema_crosses)                       { why = "CROSSES";   g_blk_trend++; return false; }
      if(max_extension_atr > 0 && F.ext_atr > max_extension_atr) { why = "EXTENDED"; g_blk_trend++; return false; }
   }
   if(g_regime && F.reg_ok)
   {
      if(F.er < minimum_efficiency_ratio || F.er > maximum_efficiency_ratio) { why = "REG_ER";      g_blk_regime++; return false; }
      if(F.persist < minimum_trend_persistence)                               { why = "REG_PERSIST"; g_blk_regime++; return false; }
      if((1.0 - F.range_ratio) > maximum_recent_range_compression)            { why = "REG_COMPRESS";g_blk_regime++; return false; }
      if(F.trend_ok && F.reg_crosses > maximum_ema_crosses)                   { why = "REG_CROSSES"; g_blk_regime++; return false; }
   }
   return true;
}

bool BreakoutQualityOK(bool is_buy, double swing, string &why)
{
   double o = iOpen(_Symbol, timeframe, 1), h = iHigh(_Symbol, timeframe, 1);
   double l = iLow(_Symbol, timeframe, 1),  c = iClose(_Symbol, timeframe, 1);
   double rng = h - l, ap = F.atr_ok ? F.atr_pts * _Point : 0.0;

   if(ap > 0)
   {
      if(minimum_breakout_body_atr > 0 && MathAbs(c - o) / ap < minimum_breakout_body_atr)
      { why = "BQ_BODY"; g_blk_bq++; return false; }
      if(minimum_breakout_range_atr > 0 && rng / ap < minimum_breakout_range_atr)
      { why = "BQ_RANGE"; g_blk_bq++; return false; }
   }
   if(minimum_close_location > 0 && rng > 0)
   {
      double loc = is_buy ? (c - l) / rng : (h - c) / rng;
      if(loc < minimum_close_location) { why = "BQ_CLOSELOC"; g_blk_bq++; return false; }
   }
   if(require_body_direction && (is_buy ? c <= o : c >= o)) { why = "BQ_BODYDIR"; g_blk_bq++; return false; }
   if(require_close_beyond_swing && (is_buy ? c <= swing : c >= swing)) { why = "BQ_NOCLOSE"; g_blk_bq++; return false; }
   if(enable_compression_filter && ap > 0)
   {
      double hh = -DBL_MAX, ll = DBL_MAX;
      for(int s = 1; s <= MathMax(1, compression_lookback); s++)
      { hh = MathMax(hh, iHigh(_Symbol, timeframe, s)); ll = MathMin(ll, iLow(_Symbol, timeframe, s)); }
      if((hh - ll) / ap > max_prebreakout_range_atr) { why = "BQ_COMPRESS"; g_blk_bq++; return false; }
   }
   return true;
}

bool DirectionOK(bool is_buy, double swing, string &why)
{
   why = "";
   if(g_trend && trend_directional && F.trend_ok)
   {
      int d = is_buy ? 1 : -1;
      if(F.confirm_sign != d)                                   { why = "TREND_DIR_EMA";   g_blk_trend++; return false; }
      if(is_buy ? !(F.dip > F.dim) : !(F.dim > F.dip))          { why = "TREND_DIR_DI";    g_blk_trend++; return false; }
      if(is_buy ? F.slope_atr < 0 : F.slope_atr > 0)            { why = "TREND_DIR_SLOPE"; g_blk_trend++; return false; }
   }
   if(g_bq) return BreakoutQualityOK(is_buy, swing, why);
   return true;
}

//===================================================================
// ORIGINAL PIECES (kept identical)
//===================================================================
bool IsWithinTradingHours()
{
   if(!enable_time_filter) return true;
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int curr_h = dt.hour, s = start_h, e = end_h;
   if(s == 0 || e == 0) return true;
   return (s <= curr_h && curr_h <= e) || (s > e);
}

bool IsNewBar()
{
   datetime curr_time = iTime(_Symbol, timeframe, 0);
   if(last_bar_time != curr_time) { last_bar_time = curr_time; return true; }
   return false;
}

int CountMyPendingOrders()
{
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) count++;
   return count;
}

bool HasBuyStopOrder()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
         if(order.Type() == ORDER_TYPE_BUY_STOP) return true;
   return false;
}

bool HasSellStopOrder()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
         if(order.Type() == ORDER_TYPE_SELL_STOP) return true;
   return false;
}

bool IsTooCloseToExistingOrder(double price)
{
   double min_dist = min_order_distance_points * _Point;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
         if(MathAbs(price - order.PriceOpen()) < min_dist) return true;
   return false;
}

double FindMostRecentSwingHigh()
{
   int n = bars_lookback / 2 + 1;
   int total_bars = iBars(_Symbol, timeframe);
   if(total_bars < 2 * n + 1) return -1;
   int max_shift = MathMin(swing_search_bars, total_bars - n);
   for(int shift = n; shift < max_shift; shift++)
   {
      int start = shift - n;
      if(start < 0) continue;
      int count = 2 * n + 1;
      int highest_idx = iHighest(_Symbol, timeframe, MODE_HIGH, count, start);
      if(highest_idx == shift) return iHigh(_Symbol, timeframe, shift);
   }
   return -1;
}

double FindMostRecentSwingLow()
{
   int n = bars_lookback / 2 + 1;
   int total_bars = iBars(_Symbol, timeframe);
   if(total_bars < 2 * n + 1) return -1;
   int max_shift = MathMin(swing_search_bars, total_bars - n);
   for(int shift = n; shift < max_shift; shift++)
   {
      int start = shift - n;
      if(start < 0) continue;
      int count = 2 * n + 1;
      int lowest_idx = iLowest(_Symbol, timeframe, MODE_LOW, count, start);
      if(lowest_idx == shift) return iLow(_Symbol, timeframe, shift);
   }
   return -1;
}

bool IsNewsTime()  { return false; }   // original stub (no calendar in tester)

bool IsRSIExtreme()
{
   double rsi[1];
   if(CopyBuffer(rsi_handle, 0, 0, 1, rsi) != 1) return false;
   return (rsi[0] > rsi_upper || rsi[0] < rsi_lower);
}

bool IsMADeviationTooHigh()
{
   double ma[1];
   if(CopyBuffer(ma_handle, 0, 0, 1, ma) != 1) return false;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double dev = MathAbs((ask - ma[0]) / ma[0]) * 100;
   return (dev > ma_threshold_percent);
}

void CloseAllPendingOrders()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
         trade.OrderDelete(order.Ticket());
}

// original lot formula (silently floors to minimum lot - kept for baseline fidelity)
double CalcLotsOriginal(double risk_dist)
{
   double balance  = AccountInfoDouble(ACCOUNT_BALANCE);
   double risk_amt = balance * (risk_percent / 100.0);
   double tick_val = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tick_val == 0) tick_val = 1.0;
   double sl_pts = risk_dist / _Point;
   double lots = risk_amt / (sl_pts * tick_val);
   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double max_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   lots = MathMax(min_lot, MathMin(max_lot, MathRound(lots / step) * step));
   return lots;
}

//===================================================================
// LOT SIZING (mode-selectable)
//===================================================================
double ComputeLots(bool is_buy, double entry, double sl, double sl_dist)
{
   if(g_risk == RISK_MODE_ORIGINAL)
      return MathMin(CalcLotsOriginal(sl_dist), max_lots);

   if(g_risk == RISK_MODE_FIXED_LOT)
      return NormVolDown(MathMin(fixed_lot, max_lots));

   // PERCENT_RISK: real loss-at-SL via OrderCalcProfit; never silently raised to min lot
   double profit = 0;
   if(!OrderCalcProfit(is_buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, 1.0, entry, sl, profit)) return 0.0;
   double loss_per_lot = MathAbs(profit);
   if(loss_per_lot <= 0) return 0.0;
   double risk_money = AccountInfoDouble(ACCOUNT_BALANCE) * risk_percent / 100.0;
   double lots = NormVolDown(MathMin(risk_money / loss_per_lot, max_lots));
   double floor_lot = MathMax(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN), minimum_lot);
   if(lots <= 0.0 || lots < floor_lot) { g_blk_risk++; return 0.0; }
   return lots;
}

//===================================================================
// ORDER PLACEMENT (unified buy/sell; MODE_0 path = original sequence)
//===================================================================
bool SendStopOrder(bool is_buy, double entry, double swing)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   if(is_buy  && ask >= entry) return false;   // breakout already hit
   if(!is_buy && bid <= entry) return false;

   double gap = is_buy ? entry - ask : bid - entry;
   if(g_execbuf && gap < execution_buffer_points * _Point) { g_blk_exec++; return false; }
   if(g_pendctl && maximum_order_distance_points > 0 && gap > maximum_order_distance_points * _Point)
   { g_blk_dist++; return false; }

   double ap = F.atr_ok ? F.atr_pts * _Point : 0.0;
   double sl_dist = SL_points * _Point, tp_dist = TP_points * _Point;
   if(g_slATR)
   {
      if(ap <= 0) return false;
      sl_dist = ClampPts(ap * atr_sl_multiplier / _Point, atr_sl_min_points, atr_sl_max_points) * _Point;
   }
   if(g_tpATR)
   {
      if(ap <= 0) return false;
      tp_dist = ClampPts(ap * atr_tp_multiplier / _Point, atr_tp_min_points, atr_tp_max_points) * _Point;
   }
   bool use_tp = (g_exit != EXIT_MODE_TRAILING_ONLY);

   double sl = is_buy ? entry - sl_dist : entry + sl_dist;
   double tp = use_tp ? (is_buy ? entry + tp_dist : entry - tp_dist) : 0.0;
   if(g_norm)
   {
      entry = NormalizeDouble(entry, _Digits);
      sl    = NormalizeDouble(sl, _Digits);
      if(tp > 0) tp = NormalizeDouble(tp, _Digits);
   }

   double lots = ComputeLots(is_buy, entry, sl, sl_dist);
   if(lots <= 0.0) return false;

   double margin_req = 0;
   if(!OrderCalcMargin(is_buy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP, _Symbol, lots, entry, margin_req)) return false;
   double free_marg = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(margin_req > free_marg * 0.5) return false;

   datetime exp = iTime(_Symbol, timeframe, 0) + expiration_bars * PeriodSeconds(timeframe);
   ENUM_ORDER_TYPE_TIME tt = (expiration_bars > 0 || !g_nonorig) ? ORDER_TIME_SPECIFIED : ORDER_TIME_GTC;

   bool ok = is_buy ? trade.BuyStop(lots, entry, _Symbol, sl, tp, tt, exp, comment_str)
                    : trade.SellStop(lots, entry, _Symbol, sl, tp, tt, exp, comment_str);
   if(!ok)
   {
      if(verbose_prints) Print("ORDER FAILED: ", trade.ResultRetcodeDescription());
      return false;
   }

   if(is_buy) g_orders_buy++; else g_orders_sell++;

   if(g_log_on)
   {
      double p = 0, risk_money = 0;
      if(OrderCalcProfit(is_buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, entry, sl, p)) risk_money = MathAbs(p);
      int n = ArraySize(g_tr);
      ArrayResize(g_tr, n + 1);
      g_tr[n].id = trade.ResultOrder();   g_tr[n].pos_id = 0;     g_tr[n].filled = false;
      g_tr[n].dir = is_buy ? 1 : -1;      g_tr[n].t_place = TimeCurrent(); g_tr[n].t_open = 0;
      g_tr[n].entry = entry; g_tr[n].sl = sl; g_tr[n].tp = tp; g_tr[n].lots = lots;
      g_tr[n].r_dist = MathAbs(entry - sl); g_tr[n].risk_money = risk_money; g_tr[n].open_price = 0;
      g_tr[n].spread_pts = CurrentSpreadPoints(); g_tr[n].atr_pts = F.atr_pts;
      g_tr[n].adx = F.adx; g_tr[n].dip = F.dip; g_tr[n].dim = F.dim; g_tr[n].ef = F.ef; g_tr[n].es = F.es;
      g_tr[n].slope = F.slope_atr; g_tr[n].swing = swing; g_tr[n].dist_trigger = gap / _Point;
      g_tr[n].mfe = 0; g_tr[n].mae = 0;
      g_tr[n].reason = (is_buy ? "BUY_STOP@swing_high " : "SELL_STOP@swing_low ") + DoubleToString(swing, _Digits);
      if(verbose_prints) Print("ORDER ", g_tr[n].reason, " lots=", Dbl(lots, 2), " risk$=", Dbl(risk_money, 2));
   }
   return true;
}

//===================================================================
// PENDING ORDER MANAGEMENT (MODE 2/4 only)
//===================================================================
void ManagePendingOrders()
{
   if(!refresh_pending_orders && !replace_old_pending_order) return;
   double hi = FindMostRecentSwingHigh(), lo = FindMostRecentSwingLow();
   double extra_px = g_extra_entry_pts * _Point;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(!order.SelectByIndex(i)) continue;
      if(order.Symbol() != _Symbol || order.Magic() != magic_number) continue;
      ENUM_ORDER_TYPE t = order.Type();
      if(t != ORDER_TYPE_BUY_STOP && t != ORDER_TYPE_SELL_STOP) continue;

      bool del = false;
      if(replace_old_pending_order && max_pending_age_bars > 0)
      {
         long age = (long)((TimeCurrent() - order.TimeSetup()) / PeriodSeconds(timeframe));
         if(age >= max_pending_age_bars) del = true;
      }
      if(!del && refresh_pending_orders)
      {
         double desired = 0;
         if(t == ORDER_TYPE_BUY_STOP  && hi > 0) desired = hi + order_distance_point + extra_px;
         if(t == ORDER_TYPE_SELL_STOP && lo > 0) desired = lo - order_distance_point - extra_px;
         if(desired > 0 && MathAbs(desired - order.PriceOpen()) >= refresh_threshold_points * _Point) del = true;
      }
      if(del && trade.OrderDelete(order.Ticket())) g_refreshed++;
   }
}

//===================================================================
// TRAILING
//===================================================================
void TrailStopOriginal()   // byte-for-byte the original logic
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Symbol() != _Symbol || pos.Magic() != magic_number) continue;
      if(pos.PositionType() == POSITION_TYPE_BUY)
      {
         double profit = bid - pos.PriceOpen();
         if(profit > TSL_trigger_points * _Point)
         {
            double new_sl = bid - TSL_points * _Point;
            if(new_sl > pos.StopLoss() + _Point)
               trade.PositionModify(pos.Ticket(), new_sl, pos.TakeProfit());
         }
      }
      else
      {
         double profit = pos.PriceOpen() - ask;
         if(profit > TSL_trigger_points * _Point)
         {
            double new_sl = ask + TSL_points * _Point;
            if(pos.StopLoss() == 0 || new_sl < pos.StopLoss() - _Point)
               trade.PositionModify(pos.Ticket(), new_sl, pos.TakeProfit());
         }
      }
   }
}

void TrailStopGeneric()    // FIXED / ATR / R
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double step = MathMax(1, trail_step_points) * _Point;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Symbol() != _Symbol || pos.Magic() != magic_number) continue;

      bool   is_buy = (pos.PositionType() == POSITION_TYPE_BUY);
      double open = pos.PriceOpen(), cur = pos.StopLoss();
      double price = is_buy ? bid : ask;
      double profit = is_buy ? bid - open : open - ask;
      double new_sl = 0; bool want = false;

      if(g_trail == TRAIL_MODE_FIXED)
      {
         if(profit > trail_fixed_trigger_points * _Point)
         { new_sl = is_buy ? price - trail_fixed_distance_points * _Point : price + trail_fixed_distance_points * _Point; want = true; }
      }
      else if(g_trail == TRAIL_MODE_ATR)
      {
         double a = F.atr_ok ? F.atr_pts * _Point : 0.0;
         if(a > 0 && profit >= trail_start_atr * a)
         { new_sl = is_buy ? price - trail_distance_atr * a : price + trail_distance_atr * a; want = true; }
      }
      else if(g_trail == TRAIL_MODE_R)
      {
         int k = FindTrByPos((ulong)pos.Identifier());
         if(k < 0) continue;
         double r = g_tr[k].r_dist;
         if(r <= 0) continue;
         if(breakeven_R > 0 && profit >= breakeven_R * r) { new_sl = open; want = true; }
         if(trail_start_R > 0 && profit >= trail_start_R * r)
         {
            double t = is_buy ? price - trail_distance_R * r : price + trail_distance_R * r;
            if(!want || (is_buy ? t > new_sl : t < new_sl)) { new_sl = t; want = true; }
         }
      }
      if(!want) continue;

      new_sl = NormalizeDouble(new_sl, _Digits);
      if(is_buy  && cur > 0 && new_sl <= cur + step) continue;   // only tighten, by at least one step
      if(!is_buy && cur > 0 && new_sl >= cur - step) continue;
      trade.PositionModify(pos.Ticket(), new_sl, pos.TakeProfit());
   }
}

void TrailStop()
{
   if(g_trail == TRAIL_MODE_OFF) return;
   if(g_trail == TRAIL_MODE_ORIGINAL) TrailStopOriginal();
   else TrailStopGeneric();
}

//===================================================================
// MAIN LOGIC (per new bar)
//===================================================================
void OnNewBarLogic()
{
   if(g_need_feat) ComputeFeatures();
   if(g_log_on) CleanupTrackers();
   if(g_pendctl) ManagePendingOrders();

   int current_orders = CountMyPendingOrders();
   if(current_orders >= max_pending_orders) return;

   // original filters
   bool filter_active = false;
   if(enable_news_filter && IsNewsTime())       filter_active = true;
   if(enable_rsi_filter  && IsRSIExtreme())     filter_active = true;
   if(enable_ma_filter   && IsMADeviationTooHigh()) filter_active = true;
   if(filter_active) { g_blk_origfilter++; CloseAllPendingOrders(); return; }

   // new market-state modules (mode-gated; all flags off => pass-through)
   string why = "";
   if(!MarketStateOK(why))
   {
      if(g_nonorig && cancel_pending_on_block) CloseAllPendingOrders();
      return;
   }

   double recent_high = FindMostRecentSwingHigh();
   double recent_low  = FindMostRecentSwingLow();
   double extra_px = g_extra_entry_pts * _Point;

   bool allow_b = g_pendctl ? allow_buy_stop  : true;
   bool allow_s = g_pendctl ? allow_sell_stop : true;
   bool one_dir = g_pendctl ? one_order_per_direction : true;

   bool can_buy = (recent_high > 0) && allow_b &&
                  (one_dir ? !HasBuyStopOrder() : CountMyPendingOrders() < max_pending_orders);
   if(can_buy)
   {
      double buy_entry = recent_high + order_distance_point + extra_px;
      if(!IsTooCloseToExistingOrder(buy_entry))
      {
         if(DirectionOK(true, recent_high, why)) SendStopOrder(true, buy_entry, recent_high);
      }
   }

   bool can_sell = (recent_low > 0) && allow_s &&
                   (one_dir ? !HasSellStopOrder() : CountMyPendingOrders() < max_pending_orders);
   if(can_sell)
   {
      double sell_entry = recent_low - order_distance_point - extra_px;
      if(!IsTooCloseToExistingOrder(sell_entry))
      {
         if(DirectionOK(false, recent_low, why)) SendStopOrder(false, sell_entry, recent_low);
      }
   }
}

void OnTick()
{
   TrackEquity();
   UpdateExcursions();

   if(!IsWithinTradingHours())
   {
      if(OrdersTotal() > 0) CloseAllPendingOrders();
      return;
   }

   TrailStop();
   if(!IsNewBar()) return;
   OnNewBarLogic();
}

//===================================================================
// TRADE LOG (one CSV row per closed trade)
//===================================================================
void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD || trans.deal == 0) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if((long)HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != magic_number) return;
   if(!g_log_on) return;

   long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   ulong pid  = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);

   if(entry == DEAL_ENTRY_IN)
   {
      int k = FindTrByOrder((ulong)HistoryDealGetInteger(trans.deal, DEAL_ORDER));
      if(k >= 0)
      {
         g_tr[k].filled     = true;
         g_tr[k].pos_id     = pid;
         g_tr[k].open_price = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
         g_tr[k].t_open     = (datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME);
      }
      return;
   }

   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_OUT_BY || entry == DEAL_ENTRY_INOUT)
   {
      int k = FindTrByPos(pid);
      if(k < 0) return;
      double exit_price = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
      double net = HistoryDealGetDouble(trans.deal, DEAL_PROFIT) + HistoryDealGetDouble(trans.deal, DEAL_SWAP) +
                   HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
      double r_price = (g_tr[k].r_dist > 0) ? (exit_price - g_tr[k].open_price) * g_tr[k].dir / g_tr[k].r_dist : 0;
      double r_money = (g_tr[k].risk_money > 0) ? net / g_tr[k].risk_money : 0;

      LogLine(h_trades,
         config_id + "," + Ts(g_tr[k].t_place) + "," + Ts(g_tr[k].t_open) + "," +
         Ts((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME)) + "," +
         (g_tr[k].dir > 0 ? "BUY" : "SELL") + "," + Dbl(g_tr[k].lots, 2) + "," +
         Dbl(g_tr[k].entry, _Digits) + "," + Dbl(g_tr[k].open_price, _Digits) + "," + Dbl(exit_price, _Digits) + "," +
         Dbl(g_tr[k].sl, _Digits) + "," + Dbl(g_tr[k].tp, _Digits) + "," +
         Dbl(g_tr[k].spread_pts, 1) + "," + Dbl(g_tr[k].atr_pts, 1) + "," + Dbl(g_tr[k].adx, 2) + "," +
         Dbl(g_tr[k].dip, 2) + "," + Dbl(g_tr[k].dim, 2) + "," + Dbl(g_tr[k].ef, _Digits) + "," +
         Dbl(g_tr[k].es, _Digits) + "," + Dbl(g_tr[k].slope, 3) + "," + Dbl(g_tr[k].swing, _Digits) + "," +
         Dbl(g_tr[k].dist_trigger, 1) + "," + g_tr[k].reason + "," + ExitReasonText(trans.deal, net) + "," +
         Dbl(net, 2) + "," + Dbl(g_tr[k].risk_money, 2) + "," + Dbl(r_price, 3) + "," + Dbl(r_money, 3) + "," +
         Dbl(g_tr[k].mfe / _Point, 1) + "," + Dbl(g_tr[k].mae / _Point, 1));
      RemoveTr(k);
   }
}

//===================================================================
// LIFECYCLE
//===================================================================
int OnInit()
{
   g_nonorig = (ea_mode != MODE_0_ORIGINAL);
   bool grpF = (ea_mode == MODE_1_FILTERS || ea_mode == MODE_4_ALL);
   bool grpE = (ea_mode == MODE_2_EXEC_PROTECTION || ea_mode == MODE_4_ALL);
   bool grpT = (ea_mode == MODE_3_TREND_REGIME || ea_mode == MODE_4_ALL);

   g_atr_filter = grpF && enable_atr_filter;
   g_bq         = grpF && enable_breakout_quality;
   g_spread     = grpE && enable_spread_filter;
   g_execbuf    = grpE && enable_execution_buffer;
   g_pendctl    = grpE;
   g_trend      = grpT && enable_trend_filter;
   g_regime     = grpT && enable_regime_filter;

   g_exit  = g_nonorig ? exit_mode : EXIT_MODE_ORIGINAL;
   g_trail = (g_exit == EXIT_MODE_ORIGINAL) ? TRAIL_MODE_ORIGINAL : trail_mode;
   g_risk  = g_nonorig ? risk_mode : RISK_MODE_ORIGINAL;

   g_slATR = g_nonorig && (g_exit == EXIT_MODE_ATR || (sl_mode == SL_MODE_ATR && enable_atr_sl));
   g_tpATR = g_nonorig && (g_exit == EXIT_MODE_ATR || (tp_mode == TP_MODE_ATR && enable_atr_tp));
   if(g_exit == EXIT_MODE_ORIGINAL) { g_slATR = false; g_tpATR = false; }

   g_extra_entry_pts = 0;
   if(g_bq)     g_extra_entry_pts += breakout_buffer_points;
   if(g_spread) g_extra_entry_pts += spread_buffer_points;
   g_norm = (g_slATR || g_tpATR || g_extra_entry_pts > 0);   // raw prices like the original unless a module needs rounding

   g_log_on = enable_logging && !MQLInfoInteger(MQL_OPTIMIZATION);
   g_need_feat = (g_atr_filter || g_bq || g_trend || g_regime || g_spread || g_slATR || g_tpATR ||
                  g_trail == TRAIL_MODE_ATR || g_log_on);

   g_atf = (atr_tf   == PERIOD_CURRENT) ? timeframe : atr_tf;
   g_ttf = (trend_tf == PERIOD_CURRENT) ? timeframe : trend_tf;

   trade.SetExpertMagicNumber(magic_number);
   trade.SetDeviationInPoints(max_deviation_points);
   ENUM_FILL_MODE fm = g_nonorig ? fill_mode : FILL_FOK;
   if(fm == FILL_FOK)         trade.SetTypeFilling(ORDER_FILLING_FOK);
   else if(fm == FILL_IOC)    trade.SetTypeFilling(ORDER_FILLING_IOC);
   else if(fm == FILL_RETURN) trade.SetTypeFilling(ORDER_FILLING_RETURN);
   else                       trade.SetTypeFillingBySymbol(_Symbol);

   if(enable_rsi_filter) rsi_handle = iRSI(_Symbol, rsi_tf, rsi_period, PRICE_CLOSE);
   if(enable_ma_filter)  ma_handle  = iMA(_Symbol, ma_tf, ma_period, 0, MODE_SMA, PRICE_CLOSE);
   if((enable_rsi_filter && rsi_handle == INVALID_HANDLE) || (enable_ma_filter && ma_handle == INVALID_HANDLE))
   { Print("Indicator init failed (RSI/MA)"); return INIT_FAILED; }

   if(g_need_feat)
   {
      h_atr = iATR(_Symbol, g_atf, atr_period);
      if(h_atr == INVALID_HANDLE) { Print("ATR handle failed"); return INIT_FAILED; }
   }
   if(g_trend || g_regime || g_log_on)
   {
      h_adx = iADX(_Symbol, g_ttf, adx_period);
      h_ef  = iMA(_Symbol, g_ttf, fast_ema_period, 0, MODE_EMA, PRICE_CLOSE);
      h_es  = iMA(_Symbol, g_ttf, slow_ema_period, 0, MODE_EMA, PRICE_CLOSE);
      if(h_adx == INVALID_HANDLE || h_ef == INVALID_HANDLE || h_es == INVALID_HANDLE)
      { Print("Trend indicator handle failed"); return INIT_FAILED; }
   }

   order_distance_point = order_distance_points * _Point;
   ZeroMemory(F);
   OpenLogs();

   Print("MASTER EA init: cfg=", config_id, " mode=", EnumToString(ea_mode), " exit=", EnumToString(g_exit),
         " trail=", EnumToString(g_trail), " risk=", EnumToString(g_risk), " tf=", EnumToString(timeframe),
         " modules[atr=", g_atr_filter, " bq=", g_bq, " trend=", g_trend, " regime=", g_regime,
         " spread=", g_spread, " execbuf=", g_execbuf, " pendctl=", g_pendctl, "]");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(rsi_handle != INVALID_HANDLE) IndicatorRelease(rsi_handle);
   if(ma_handle  != INVALID_HANDLE) IndicatorRelease(ma_handle);
   if(h_atr != INVALID_HANDLE) IndicatorRelease(h_atr);
   if(h_adx != INVALID_HANDLE) IndicatorRelease(h_adx);
   if(h_ef  != INVALID_HANDLE) IndicatorRelease(h_ef);
   if(h_es  != INVALID_HANDLE) IndicatorRelease(h_es);
   CloseLogs();
}

double OnTester()
{
   if(g_log_on)
   {
      int h = FileOpen("EA_OPT\\" + config_id + "_summary.csv", FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
      if(h != INVALID_HANDLE)
      {
         LogLine(h, "key,value");
         LogLine(h, "config," + config_id);
         LogLine(h, "mode," + EnumToString(ea_mode));
         LogLine(h, "initial_deposit," + Dbl(TesterStatistics(STAT_INITIAL_DEPOSIT), 2));
         LogLine(h, "net_profit," + Dbl(TesterStatistics(STAT_PROFIT), 2));
         LogLine(h, "gross_profit," + Dbl(TesterStatistics(STAT_GROSS_PROFIT), 2));
         LogLine(h, "gross_loss," + Dbl(TesterStatistics(STAT_GROSS_LOSS), 2));
         LogLine(h, "profit_factor," + Dbl(TesterStatistics(STAT_PROFIT_FACTOR), 3));
         LogLine(h, "expected_payoff," + Dbl(TesterStatistics(STAT_EXPECTED_PAYOFF), 3));
         LogLine(h, "trades," + Dbl(TesterStatistics(STAT_TRADES), 0));
         LogLine(h, "winning_trades," + Dbl(TesterStatistics(STAT_PROFIT_TRADES), 0));
         LogLine(h, "losing_trades," + Dbl(TesterStatistics(STAT_LOSS_TRADES), 0));
         LogLine(h, "balance_dd_money," + Dbl(TesterStatistics(STAT_BALANCE_DD), 2));
         LogLine(h, "balance_dd_pct," + Dbl(TesterStatistics(STAT_BALANCEDD_PERCENT), 2));
         LogLine(h, "equity_dd_money," + Dbl(TesterStatistics(STAT_EQUITY_DD), 2));
         LogLine(h, "equity_dd_pct," + Dbl(TesterStatistics(STAT_EQUITYDD_PERCENT), 2));
         LogLine(h, "max_consec_losses," + Dbl(TesterStatistics(STAT_MAX_CONLOSSES), 0));
         LogLine(h, "largest_loss," + Dbl(TesterStatistics(STAT_MAX_LOSSTRADE), 2));
         LogLine(h, "largest_win," + Dbl(TesterStatistics(STAT_MAX_PROFITTRADE), 2));
         LogLine(h, "recovery_factor," + Dbl(TesterStatistics(STAT_RECOVERY_FACTOR), 3));
         LogLine(h, "orders_placed_buy," + IntegerToString(g_orders_buy));
         LogLine(h, "orders_placed_sell," + IntegerToString(g_orders_sell));
         LogLine(h, "blocked_origfilter," + IntegerToString(g_blk_origfilter));
         LogLine(h, "blocked_atr," + IntegerToString(g_blk_atr));
         LogLine(h, "blocked_spread," + IntegerToString(g_blk_spread));
         LogLine(h, "blocked_trend," + IntegerToString(g_blk_trend));
         LogLine(h, "blocked_regime," + IntegerToString(g_blk_regime));
         LogLine(h, "blocked_breakout_quality," + IntegerToString(g_blk_bq));
         LogLine(h, "blocked_exec_buffer," + IntegerToString(g_blk_exec));
         LogLine(h, "blocked_max_distance," + IntegerToString(g_blk_dist));
         LogLine(h, "blocked_risk," + IntegerToString(g_blk_risk));
         LogLine(h, "pending_refreshed_or_replaced," + IntegerToString(g_refreshed));
         FileClose(h);
      }
   }
   return TesterStatistics(STAT_RECOVERY_FACTOR);
}
//+------------------------------------------------------------------+
