//+------------------------------------------------------------------+
//| ScalpingBreakoutEA_TrendFiltered_V6_CapitalShield.mq5            |
//| Core: recent confirmed swing breakout with trend-regime gate     |
//| Focus: preserve the core idea while preventing stale/chop traps |
//+------------------------------------------------------------------+
#property strict
#property version "6.00"

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\OrderInfo.mqh>

CTrade trade;
CPositionInfo pos;
COrderInfo order;

//====================================================================
// Trading inputs
//====================================================================
input group "=== Trading Inputs ==="
input double risk_percent = 1.0;
input int TP_points = 250;
input double max_lots = 0.01;
input ENUM_TIMEFRAMES timeframe = PERIOD_M5;
input int magic_number = 12345;
input string comment_str = "Scalping Robot V6";

//====================================================================
// Core breakout engine
//====================================================================
input group "=== Core Breakout Engine ==="
input int bars_lookback = 3;
input int swing_search_bars = 12;
input int order_distance_points = 5;
input int min_order_distance_points = 50;
input int pending_expiry_bars = 12;
input bool refresh_to_newer_swing = true;
input int max_open_positions = 1;
input int max_pending_orders = 1;

//====================================================================
// Trend / regime gate
//====================================================================
input group "=== Trend / Regime Gate ==="
input bool enable_trend_filter = true;
input ENUM_TIMEFRAMES trend_tf = PERIOD_M5;
input int adx_period = 14;
input double min_adx = 20.0;
input double min_di_gap = 4.0;
input int fast_ema_period = 20;
input int slow_ema_period = 50;
input double min_ema_slope_atr = 0.10;
input int slope_lookback_bars = 3;
input int atr_period = 14;
input int atr_baseline_period = 50;
input double min_atr_ratio = 0.75;
input double max_atr_ratio = 1.90;
input int trend_confirm_bars = 2;
input int cross_lookback_bars = 24;
input int max_ema_crosses = 8;
input double max_extension_atr = 2.25;

// Efficiency / impulse quality. This is deliberately a soft gate.
input bool enable_efficiency_filter = true;
input int efficiency_lookback = 12;
input double min_efficiency_ratio = 0.24;
input double min_signal_body_atr = 0.20;
input double min_signal_close_location = 0.60;

//====================================================================
// Real-tick execution handling
//====================================================================
input group "=== Real-Tick Execution ==="
input bool enable_spread_guard = true;
input double max_spread_atr_ratio = 0.45;
input double hard_max_spread_points = 120.0;
input bool use_atr_stop = true;
input double sl_atr_multiplier = 0.60;
input double spread_sl_multiplier = 1.20;
input double min_sl_points = 50.0;
input double max_sl_points = 140.0;
input double minimum_reward_risk = 1.75;
input int breakout_buffer_points = 5;

//====================================================================
// Position management
//====================================================================
input group "=== Position Management ==="
input bool use_breakeven = true;
input double breakeven_R = 1.00;
input double breakeven_lock_R = 0.10;
input bool use_atr_trailing = true;
input double trail_start_R = 1.50;
input double trail_atr_multiplier = 0.80;
input double trail_min_points = 40.0;
input bool use_time_stop = true;
input int max_bars_in_trade = 18;
input double time_stop_min_R = 0.20;

//====================================================================
// Capital protection
//====================================================================
input group "=== Capital Shield ==="
input bool enable_capital_shield = true;
input double max_drawdown_from_start_pct = 20.0;
input double max_drawdown_from_peak_pct = 15.0;
input double daily_loss_limit_pct = 3.0;
input int max_consecutive_losses = 2;
input int cooldown_bars_after_loss = 8;
input bool stop_after_capital_breach = true;

//====================================================================
// Globals
//====================================================================
int adx_handle = INVALID_HANDLE;
int fast_ema_handle = INVALID_HANDLE;
int slow_ema_handle = INVALID_HANDLE;
int atr_handle = INVALID_HANDLE;

datetime last_bar_time = 0;
datetime day_anchor = 0;
datetime last_loss_time = 0;
datetime last_buy_swing_time = 0;
datetime last_sell_swing_time = 0;

double starting_equity = 0.0;
double day_start_equity = 0.0;
double peak_equity = 0.0;

int consecutive_losses = 0;
bool trading_locked = false;

ulong tracked_position_ticket = 0;
double tracked_initial_risk = 0.0;
datetime tracked_position_open_time = 0;

//====================================================================
// Small helpers
//====================================================================
bool IsNewBar()
{
   datetime t = iTime(_Symbol, timeframe, 0);
   if(t != last_bar_time)
   {
      last_bar_time = t;
      return true;
   }
   return false;
}

int CountMyPendingOrders()
{
   int c = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
         c++;
   }
   return c;
}

int CountMyOpenPositions()
{
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(pos.SelectByIndex(i) && pos.Symbol() == _Symbol && pos.Magic() == magic_number)
         c++;
   }
   return c;
}

bool HasPendingType(ENUM_ORDER_TYPE type)
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number && order.Type() == type)
         return true;
   }
   return false;
}

void DeleteMyPendingOrders()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
      {
         ulong ticket = order.Ticket();
         if(!trade.OrderDelete(ticket))
            Print("V6: pending delete failed ticket=", ticket, " / ", trade.ResultRetcodeDescription());
      }
   }
}

void CloseMyPositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(pos.SelectByIndex(i) && pos.Symbol() == _Symbol && pos.Magic() == magic_number)
      {
         ulong ticket = pos.Ticket();
         if(!trade.PositionClose(ticket))
            Print("V6: position close failed ticket=", ticket, " / ", trade.ResultRetcodeDescription());
      }
   }
}

void LockTrading(string reason)
{
   trading_locked = true;
   DeleteMyPendingOrders();
   CloseMyPositions();
   Print("V6 CAPITAL SHIELD LOCKED: ", reason,
         " | Equity=", DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY), 2),
         " | Balance=", DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2));
}

bool IsWithinTradingHours()
{
   return true; // Deliberately inactive in V6. User did not want time/news guessing.
}

void ResetDailyAnchorIfNeeded()
{
   MqlDateTime now_dt;
   TimeToStruct(TimeCurrent(), now_dt);

   if(day_anchor == 0)
   {
      day_anchor = TimeCurrent();
      day_start_equity = AccountInfoDouble(ACCOUNT_EQUITY);
      return;
   }

   MqlDateTime old_dt;
   TimeToStruct(day_anchor, old_dt);
   if(now_dt.year != old_dt.year || now_dt.mon != old_dt.mon || now_dt.day != old_dt.day)
   {
      day_anchor = TimeCurrent();
      day_start_equity = AccountInfoDouble(ACCOUNT_EQUITY);
      consecutive_losses = 0;
      last_loss_time = 0;
      Print("V6: new trading day. Daily equity anchor=", DoubleToString(day_start_equity, 2));
   }
}

bool DailyRiskOK()
{
   if(!enable_capital_shield || daily_loss_limit_pct <= 0.0) return true;
   if(day_start_equity <= 0.0) return true;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double dd_pct = (day_start_equity - equity) / day_start_equity * 100.0;
   if(dd_pct >= daily_loss_limit_pct)
   {
      LockTrading("daily loss limit reached");
      return false;
   }
   return true;
}

bool CapitalRiskOK()
{
   if(trading_locked) return false;
   if(!enable_capital_shield) return true;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > peak_equity) peak_equity = equity;

   if(starting_equity > 0.0)
   {
      double dd_start = (starting_equity - equity) / starting_equity * 100.0;
      if(dd_start >= max_drawdown_from_start_pct)
      {
         LockTrading("maximum drawdown from starting equity reached");
         return false;
      }
   }

   if(peak_equity > 0.0)
   {
      double dd_peak = (peak_equity - equity) / peak_equity * 100.0;
      if(dd_peak >= max_drawdown_from_peak_pct)
      {
         LockTrading("maximum drawdown from equity peak reached");
         return false;
      }
   }

   if(max_consecutive_losses > 0 && consecutive_losses >= max_consecutive_losses)
      return false;

   if(last_loss_time > 0 && cooldown_bars_after_loss > 0)
   {
      int bars_since_loss = iBarShift(_Symbol, timeframe, last_loss_time, false);
      if(bars_since_loss >= 0 && bars_since_loss < cooldown_bars_after_loss)
         return false;
   }

   if(!DailyRiskOK()) return false;
   return true;
}

//====================================================================
// Indicator helpers
//====================================================================
bool CopyVal(int handle, int buffer, int shift, double &v)
{
   double a[1];
   if(CopyBuffer(handle, buffer, shift, 1, a) != 1) return false;
   v = a[0];
   return true;
}

double CurrentSpreadPoints()
{
   double a = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double b = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(a <= 0.0 || b <= 0.0) return 999999.0;
   return (a - b) / _Point;
}

double CurrentATRPoints()
{
   double atr = 0.0;
   if(!CopyVal(atr_handle, 0, 1, atr) || atr <= 0.0) return 0.0;
   return atr / _Point;
}

bool SpreadOK(double atr_points)
{
   if(!enable_spread_guard) return true;
   double spread = CurrentSpreadPoints();
   if(spread >= hard_max_spread_points) return false;
   if(atr_points <= 0.0) return false;
   return spread <= atr_points * max_spread_atr_ratio;
}

int CountEMACrosses()
{
   int n = MathMax(4, cross_lookback_bars);
   double fast[];
   double slow[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);

   if(CopyBuffer(fast_ema_handle, 0, 1, n + 2, fast) < n + 2) return 999;
   if(CopyBuffer(slow_ema_handle, 0, 1, n + 2, slow) < n + 2) return 999;

   int crosses = 0;
   for(int i = 1; i < n; i++)
   {
      double a = fast[i] - slow[i];
      double b = fast[i + 1] - slow[i + 1];
      if(a * b < 0.0) crosses++;
   }
   return crosses;
}

bool EfficiencyOK()
{
   if(!enable_efficiency_filter) return true;

   int n = MathMax(4, efficiency_lookback);
   double c[];
   ArraySetAsSeries(c, true);
   if(CopyClose(_Symbol, trend_tf, 1, n + 1, c) < n + 1) return false;

   double net = MathAbs(c[0] - c[n]);
   double path = 0.0;
   for(int i = 0; i < n; i++) path += MathAbs(c[i] - c[i + 1]);
   if(path <= 0.0) return false;

   return (net / path) >= min_efficiency_ratio;
}

bool TrendOK(int &dir)
{
   dir = 0;
   if(!enable_trend_filter)
   {
      dir = 1;
      return true;
   }

   double adx = 0.0, plus = 0.0, minus = 0.0, fast = 0.0, slow = 0.0, atr = 0.0;
   if(!CopyVal(adx_handle, 0, 1, adx) ||
      !CopyVal(adx_handle, 1, 1, plus) ||
      !CopyVal(adx_handle, 2, 1, minus) ||
      !CopyVal(fast_ema_handle, 0, 1, fast) ||
      !CopyVal(slow_ema_handle, 0, 1, slow) ||
      !CopyVal(atr_handle, 0, 1, atr)) return false;

   if(atr <= 0.0) return false;

   double oldfast = 0.0;
   if(!CopyVal(fast_ema_handle, 0, 1 + slope_lookback_bars, oldfast)) return false;
   double slope_atr = MathAbs(fast - oldfast) / atr;

   double av[];
   ArraySetAsSeries(av, true);
   if(CopyBuffer(atr_handle, 0, 1, atr_baseline_period, av) < atr_baseline_period) return false;
   double baseline = 0.0;
   for(int i = 0; i < atr_baseline_period; i++) baseline += av[i];
   baseline /= atr_baseline_period;
   if(baseline <= 0.0) return false;
   double atr_ratio = atr / baseline;

   bool bull = fast > slow && plus > minus;
   bool bear = fast < slow && minus > plus;
   if(!bull && !bear) return false;

   if(adx < min_adx) return false;
   if(MathAbs(plus - minus) < min_di_gap) return false;
   if(slope_atr < min_ema_slope_atr && atr_ratio < min_atr_ratio) return false;
   if(atr_ratio > max_atr_ratio) return false;
   if(CountEMACrosses() > max_ema_crosses) return false;
   if(!EfficiencyOK()) return false;

   double mid = (SymbolInfoDouble(_Symbol, SYMBOL_BID) + SymbolInfoDouble(_Symbol, SYMBOL_ASK)) * 0.5;
   if(MathAbs(mid - fast) > max_extension_atr * atr) return false;

   // Require directional agreement on prior closed bars; no intrabar look-ahead.
   for(int s = 1; s <= trend_confirm_bars; s++)
   {
      double f = 0.0, sl = 0.0, p = 0.0, m = 0.0, a = 0.0;
      if(!CopyVal(fast_ema_handle, 0, s, f) ||
         !CopyVal(slow_ema_handle, 0, s, sl) ||
         !CopyVal(adx_handle, 1, s, p) ||
         !CopyVal(adx_handle, 2, s, m) ||
         !CopyVal(adx_handle, 0, s, a)) return false;
      if(a < min_adx) return false;
      if(bull && !(f > sl && p > m)) return false;
      if(bear && !(f < sl && m > p)) return false;
   }

   dir = bull ? 1 : -1;
   return true;
}

//====================================================================
// Confirmed swing detection
//====================================================================
bool FindRecentSwing(bool want_high, double &price, datetime &swing_time)
{
   price = -1.0;
   swing_time = 0;

   int total = iBars(_Symbol, timeframe);
   if(total < 20) return false;

   int n = MathMax(2, bars_lookback / 2 + 1);
   int first_shift = n + 1; // all bars used in the swing are closed
   int max_shift = MathMin(swing_search_bars, total - n - 2);
   if(max_shift < first_shift) return false;

   int count = 2 * n + 1;
   for(int shift = first_shift; shift <= max_shift; shift++)
   {
      int start = shift - n;
      int idx = want_high
                ? iHighest(_Symbol, timeframe, MODE_HIGH, count, start)
                : iLowest(_Symbol, timeframe, MODE_LOW, count, start);
      if(idx == shift)
      {
         price = want_high ? iHigh(_Symbol, timeframe, shift) : iLow(_Symbol, timeframe, shift);
         swing_time = iTime(_Symbol, timeframe, shift);
         return price > 0.0 && swing_time > 0;
      }
   }
   return false;
}

bool SignalQualityOK(int dir, double swing_price)
{
   double o = iOpen(_Symbol, timeframe, 1);
   double h = iHigh(_Symbol, timeframe, 1);
   double l = iLow(_Symbol, timeframe, 1);
   double c = iClose(_Symbol, timeframe, 1);
   double atr = 0.0;
   if(!CopyVal(atr_handle, 0, 1, atr) || atr <= 0.0) return false;

   double range = h - l;
   if(range <= 0.0) return false;

   double body = MathAbs(c - o);
   if(body < min_signal_body_atr * atr) return false;

   double close_loc = (c - l) / range;
   if(dir > 0)
   {
      if(c <= o) return false;
      if(close_loc < min_signal_close_location) return false;
      // Do not chase a breakout that has already travelled too far on the close.
      if(c > swing_price + atr * 0.35) return false;
   }
   else
   {
      if(c >= o) return false;
      if(close_loc > 1.0 - min_signal_close_location) return false;
      if(c < swing_price - atr * 0.35) return false;
   }
   return true;
}

bool IsTooCloseToExistingOrder(double price)
{
   double min_dist = min_order_distance_points * _Point;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number)
      {
         if(MathAbs(price - order.PriceOpen()) < min_dist) return true;
      }
   }
   return false;
}

int BrokerStopsLevelPoints()
{
   long stops = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   if(stops < 0) stops = 0;
   return (int)stops;
}

//====================================================================
// Risk / execution
//====================================================================
double EffectiveSLPoints(double atr_points, double spread_points)
{
   double sl = min_sl_points;
   if(use_atr_stop) sl = MathMax(sl, atr_points * sl_atr_multiplier);
   sl = MathMax(sl, spread_points * spread_sl_multiplier);
   return MathMin(sl, max_sl_points);
}

double CalculateLotSize(double risk_dist_price)
{
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double risk_amt = balance * risk_percent / 100.0;

   double tick_size = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tick_value <= 0.0) tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tick_size <= 0.0 || tick_value <= 0.0) return 0.0;

   double loss_per_lot = (risk_dist_price / tick_size) * tick_value;
   if(loss_per_lot <= 0.0) return 0.0;

   double lots = risk_amt / loss_per_lot;
   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double max_lot_symbol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0) step = min_lot;

   lots = MathFloor(lots / step) * step;
   lots = MathMin(max_lots, MathMin(max_lot_symbol, lots));

   if(lots < min_lot) return 0.0; // Never force a too-large minimum-lot risk.
   return NormalizeDouble(lots, 2);
}

bool MarginOK(ENUM_ORDER_TYPE type, double lots, double price)
{
   double req = 0.0;
   if(!OrderCalcMargin(type, _Symbol, lots, price, req)) return false;
   return req <= AccountInfoDouble(ACCOUNT_MARGIN_FREE) * 0.40;
}

bool RiskDistanceOK(double sl_points)
{
   if(sl_points <= 0.0) return false;
   if(sl_points > max_sl_points) return false;
   if(TP_points <= 0) return false;
   return ((double)TP_points / sl_points) >= minimum_reward_risk;
}

//====================================================================
// Pending-order hygiene
//====================================================================
void CleanStalePendings()
{
   if(pending_expiry_bars <= 0) return;

   datetime now = TimeCurrent();
   long max_age_seconds = (long)pending_expiry_bars * PeriodSeconds(timeframe);

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(!order.SelectByIndex(i)) continue;
      if(order.Symbol() != _Symbol || order.Magic() != magic_number) continue;

      datetime setup = order.TimeSetup();
      if(setup > 0 && (long)(now - setup) >= max_age_seconds)
      {
         ulong ticket = order.Ticket();
         if(trade.OrderDelete(ticket))
            Print("V6: stale pending removed ticket=", ticket);
      }
   }
}

void RefreshPendingAgainstCurrentSwing(int dir, double swing_price, datetime swing_time)
{
   if(!refresh_to_newer_swing) return;
   if(swing_time <= 0) return;

   ENUM_ORDER_TYPE wanted = (dir > 0) ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(!order.SelectByIndex(i)) continue;
      if(order.Symbol() != _Symbol || order.Magic() != magic_number || order.Type() != wanted) continue;

      // We remember the swing that created our current pending order. If a newer
      // confirmed swing appears, discard the older pending rather than carrying
      // a stale breakout level into a new market structure.
      datetime remembered = (dir > 0) ? last_buy_swing_time : last_sell_swing_time;
      if(remembered > 0 && swing_time > remembered)
      {
         ulong ticket = order.Ticket();
         if(trade.OrderDelete(ticket))
            Print("V6: newer swing replaced stale ", dir > 0 ? "BUY" : "SELL", " pending.");
      }
   }
}

//====================================================================
// Order placement
//====================================================================
void SendBuyOrder(double swing_high, datetime swing_time, double atr_points, double spread_points)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(ask <= 0.0) return;

   int broker_min = BrokerStopsLevelPoints() + 2;
   int buffer = MathMax(order_distance_points, MathMax(breakout_buffer_points, broker_min));
   double entry = swing_high + buffer * _Point;
   if(entry <= ask) return;

   double sl_points = EffectiveSLPoints(atr_points, spread_points);
   if(!RiskDistanceOK(sl_points))
   {
      Print("V6 BUY skipped: SL too wide for TP/RR. SL=", DoubleToString(sl_points, 1), " TP=", TP_points);
      return;
   }

   double sl = entry - sl_points * _Point;
   double tp = entry + TP_points * _Point;
   double lots = CalculateLotSize(sl_points * _Point);
   if(lots <= 0.0)
   {
      Print("V6 BUY skipped: minimum lot would exceed risk target.");
      return;
   }
   if(!MarginOK(ORDER_TYPE_BUY_STOP, lots, entry))
   {
      Print("V6 BUY skipped: margin protection.");
      return;
   }

   datetime exp = iTime(_Symbol, timeframe, 0) + pending_expiry_bars * PeriodSeconds(timeframe);
   if(trade.BuyStop(lots, NormalizeDouble(entry, _Digits), _Symbol,
                    NormalizeDouble(sl, _Digits), NormalizeDouble(tp, _Digits),
                    ORDER_TIME_SPECIFIED, exp, comment_str))
   {
      last_buy_swing_time = swing_time;
      Print("V6 BUY SETUP | swing=", DoubleToString(swing_high, _Digits),
            " entry=", DoubleToString(entry, _Digits),
            " SLpts=", DoubleToString(sl_points, 1),
            " lots=", DoubleToString(lots, 2),
            " spread=", DoubleToString(spread_points, 1));
   }
   else
      Print("V6 BUY STOP FAILED: ", trade.ResultRetcodeDescription());
}

void SendSellOrder(double swing_low, datetime swing_time, double atr_points, double spread_points)
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(bid <= 0.0) return;

   int broker_min = BrokerStopsLevelPoints() + 2;
   int buffer = MathMax(order_distance_points, MathMax(breakout_buffer_points, broker_min));
   double entry = swing_low - buffer * _Point;
   if(entry >= bid) return;

   double sl_points = EffectiveSLPoints(atr_points, spread_points);
   if(!RiskDistanceOK(sl_points))
   {
      Print("V6 SELL skipped: SL too wide for TP/RR. SL=", DoubleToString(sl_points, 1), " TP=", TP_points);
      return;
   }

   double sl = entry + sl_points * _Point;
   double tp = entry - TP_points * _Point;
   double lots = CalculateLotSize(sl_points * _Point);
   if(lots <= 0.0)
   {
      Print("V6 SELL skipped: minimum lot would exceed risk target.");
      return;
   }
   if(!MarginOK(ORDER_TYPE_SELL_STOP, lots, entry))
   {
      Print("V6 SELL skipped: margin protection.");
      return;
   }

   datetime exp = iTime(_Symbol, timeframe, 0) + pending_expiry_bars * PeriodSeconds(timeframe);
   if(trade.SellStop(lots, NormalizeDouble(entry, _Digits), _Symbol,
                     NormalizeDouble(sl, _Digits), NormalizeDouble(tp, _Digits),
                     ORDER_TIME_SPECIFIED, exp, comment_str))
   {
      last_sell_swing_time = swing_time;
      Print("V6 SELL SETUP | swing=", DoubleToString(swing_low, _Digits),
            " entry=", DoubleToString(entry, _Digits),
            " SLpts=", DoubleToString(sl_points, 1),
            " lots=", DoubleToString(lots, 2),
            " spread=", DoubleToString(spread_points, 1));
   }
   else
      Print("V6 SELL STOP FAILED: ", trade.ResultRetcodeDescription());
}

//====================================================================
// Position management: no 1-point trailing anymore
//====================================================================
void ManagePositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Symbol() != _Symbol || pos.Magic() != magic_number) continue;

      ulong ticket = pos.Ticket();
      if(ticket != tracked_position_ticket)
      {
         tracked_position_ticket = ticket;
         tracked_initial_risk = MathAbs(pos.PriceOpen() - pos.StopLoss());
         tracked_position_open_time = pos.Time();
         if(tracked_initial_risk <= 0.0) tracked_initial_risk = MathMax(min_sl_points * _Point, _Point);
      }

      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double atr = 0.0;
      CopyVal(atr_handle, 0, 1, atr);

      double profit_distance = 0.0;
      if(pos.PositionType() == POSITION_TYPE_BUY) profit_distance = bid - pos.PriceOpen();
      else profit_distance = pos.PriceOpen() - ask;

      double R = profit_distance / tracked_initial_risk;

      // Time stop only removes stagnant losers / near-flat trades.
      if(use_time_stop && tracked_position_open_time > 0)
      {
         int bars_open = iBarShift(_Symbol, timeframe, tracked_position_open_time, false);
         if(bars_open >= max_bars_in_trade && R < time_stop_min_R)
         {
            if(trade.PositionClose(ticket))
               Print("V6 TIME STOP: closed stagnant position.");
            continue;
         }
      }

      // Break-even after 1R, with a small locked profit rather than a fragile 1-point trail.
      if(use_breakeven && R >= breakeven_R)
      {
         double lock = tracked_initial_risk * breakeven_lock_R;
         double new_sl = 0.0;
         if(pos.PositionType() == POSITION_TYPE_BUY)
            new_sl = pos.PriceOpen() + lock;
         else
            new_sl = pos.PriceOpen() - lock;

         new_sl = NormalizeDouble(new_sl, _Digits);
         if(pos.PositionType() == POSITION_TYPE_BUY)
         {
            if(pos.StopLoss() == 0.0 || new_sl > pos.StopLoss() + _Point)
               trade.PositionModify(ticket, new_sl, pos.TakeProfit());
         }
         else
         {
            if(pos.StopLoss() == 0.0 || new_sl < pos.StopLoss() - _Point)
               trade.PositionModify(ticket, new_sl, pos.TakeProfit());
         }
      }

      // ATR trailing starts only after a meaningful move.
      if(use_atr_trailing && R >= trail_start_R && atr > 0.0)
      {
         double dist = MathMax(trail_min_points * _Point, atr * trail_atr_multiplier);
         double new_sl = 0.0;

         if(pos.PositionType() == POSITION_TYPE_BUY)
         {
            new_sl = NormalizeDouble(bid - dist, _Digits);
            if(new_sl > pos.StopLoss() + _Point && new_sl < bid)
               trade.PositionModify(ticket, new_sl, pos.TakeProfit());
         }
         else
         {
            new_sl = NormalizeDouble(ask + dist, _Digits);
            if((pos.StopLoss() == 0.0 || new_sl < pos.StopLoss() - _Point) && new_sl > ask)
               trade.PositionModify(ticket, new_sl, pos.TakeProfit());
         }
      }
   }

   if(CountMyOpenPositions() == 0)
   {
      tracked_position_ticket = 0;
      tracked_initial_risk = 0.0;
      tracked_position_open_time = 0;
   }
}

//====================================================================
// Initialization / shutdown
//====================================================================
int OnInit()
{
   trade.SetExpertMagicNumber(magic_number);
   trade.SetDeviationInPoints(10);
   trade.SetTypeFillingBySymbol(_Symbol);

   adx_handle = iADX(_Symbol, trend_tf, adx_period);
   fast_ema_handle = iMA(_Symbol, trend_tf, fast_ema_period, 0, MODE_EMA, PRICE_CLOSE);
   slow_ema_handle = iMA(_Symbol, trend_tf, slow_ema_period, 0, MODE_EMA, PRICE_CLOSE);
   atr_handle = iATR(_Symbol, trend_tf, atr_period);

   if(adx_handle == INVALID_HANDLE || fast_ema_handle == INVALID_HANDLE ||
      slow_ema_handle == INVALID_HANDLE || atr_handle == INVALID_HANDLE)
      return INIT_FAILED;

   starting_equity = AccountInfoDouble(ACCOUNT_EQUITY);
   day_start_equity = starting_equity;
   peak_equity = starting_equity;
   day_anchor = TimeCurrent();

   Print("V6 INIT | start equity=", DoubleToString(starting_equity, 2),
         " | max DD start=", DoubleToString(max_drawdown_from_start_pct, 1), "%",
         " | max DD peak=", DoubleToString(max_drawdown_from_peak_pct, 1), "%",
         " | max consecutive losses=", max_consecutive_losses,
         " | pending age=", pending_expiry_bars, " bars");

   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(adx_handle != INVALID_HANDLE) IndicatorRelease(adx_handle);
   if(fast_ema_handle != INVALID_HANDLE) IndicatorRelease(fast_ema_handle);
   if(slow_ema_handle != INVALID_HANDLE) IndicatorRelease(slow_ema_handle);
   if(atr_handle != INVALID_HANDLE) IndicatorRelease(atr_handle);
}

//====================================================================
// Trade transaction: learn from closed trades, do not revenge-trade
//====================================================================
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD || trans.deal == 0) return;
   if(!HistoryDealSelect(trans.deal)) return;

   string sym = HistoryDealGetString(trans.deal, DEAL_SYMBOL);
   long magic = HistoryDealGetInteger(trans.deal, DEAL_MAGIC);
   long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);

   if(sym != _Symbol || magic != magic_number) return;
   if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_OUT_BY) return;

   double pnl = HistoryDealGetDouble(trans.deal, DEAL_PROFIT)
              + HistoryDealGetDouble(trans.deal, DEAL_SWAP)
              + HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);

   if(pnl < -0.0000001)
   {
      consecutive_losses++;
      last_loss_time = TimeCurrent();
      Print("V6 LOSS RECORDED | pnl=", DoubleToString(pnl, 2),
            " | consecutive losses=", consecutive_losses);
   }
   else if(pnl > 0.0000001)
   {
      consecutive_losses = 0;
      Print("V6 WIN RECORDED | pnl=", DoubleToString(pnl, 2));
   }
}

//====================================================================
// Main tick
//====================================================================
void OnTick()
{
   ResetDailyAnchorIfNeeded();
   ManagePositions();

   if(!CapitalRiskOK()) return;
   if(!IsWithinTradingHours()) return;
   if(!IsNewBar()) return;

   CleanStalePendings();

   // Never stack a new breakout while a position is active.
   if(CountMyOpenPositions() >= max_open_positions) return;
   if(CountMyPendingOrders() >= max_pending_orders) return;

   int dir = 0;
   if(!TrendOK(dir))
   {
      Print("V6 NO ENTRY: regime gate rejected.");
      return;
   }

   double atr_points = CurrentATRPoints();
   double spread_points = CurrentSpreadPoints();
   if(atr_points <= 0.0) return;
   if(!SpreadOK(atr_points))
   {
      Print("V6 NO ENTRY: spread too large | spread=", DoubleToString(spread_points, 1),
            " pts | ATR=", DoubleToString(atr_points, 1), " pts");
      return;
   }

   double swing = -1.0;
   datetime swing_time = 0;
   if(!FindRecentSwing(dir > 0, swing, swing_time))
   {
      Print("V6 NO ENTRY: no confirmed recent swing.");
      return;
   }

   // A good setup should still be near the swing. We do not chase a bar that already ran away.
   if(!SignalQualityOK(dir, swing))
   {
      Print("V6 NO ENTRY: breakout signal candle quality rejected.");
      return;
   }

   RefreshPendingAgainstCurrentSwing(dir, swing, swing_time);
   if(CountMyPendingOrders() >= max_pending_orders) return;

   if(dir > 0)
   {
      if(last_buy_swing_time == swing_time) return;
      if(HasPendingType(ORDER_TYPE_BUY_STOP)) return;

      double broker_min = (double)BrokerStopsLevelPoints() + 2.0;
      double entry = swing + MathMax((double)order_distance_points,
                                     MathMax((double)breakout_buffer_points, broker_min)) * _Point;
      if(IsTooCloseToExistingOrder(entry)) return;
      SendBuyOrder(swing, swing_time, atr_points, spread_points);
   }
   else
   {
      if(last_sell_swing_time == swing_time) return;
      if(HasPendingType(ORDER_TYPE_SELL_STOP)) return;

      double broker_min = (double)BrokerStopsLevelPoints() + 2.0;
      double entry = swing - MathMax((double)order_distance_points,
                                     MathMax((double)breakout_buffer_points, broker_min)) * _Point;
      if(IsTooCloseToExistingOrder(entry)) return;
      SendSellOrder(swing, swing_time, atr_points, spread_points);
   }
}
