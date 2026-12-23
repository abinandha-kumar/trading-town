//+------------------------------------------------------------------+

//|                                    ScalpingBreakoutEA_Fixed5.mq5|

//|                        BULK ORDER FIX - Only Recent Swings      |

//|                                   Single Order Per Direction    |

//+------------------------------------------------------------------+

#property copyright "Bulk Order Issue Fixed"

#property link      "https://www.youtube.com/watch?v=ZsxDG2fPc2U"

#property version   "1.06"

#property strict

#include <Trade\Trade.mqh>

#include <Trade\PositionInfo.mqh>

#include <Trade\OrderInfo.mqh>

CTrade trade;

CPositionInfo pos;

COrderInfo order;

//--- Inputs

input group "=== Trading Inputs ==="

input double risk_percent = 1.0;

input int TP_points = 250;

input int SL_points = 15;

input int TSL_trigger_points = 1;

input int TSL_points = 7;

input ENUM_TIMEFRAMES timeframe = PERIOD_M5;

input int magic_number = 12345;

input string comment_str = "Scalping Robot";

input double max_lots = 0.1;

input group "=== Order Control (FIX FOR BULK ORDERS) ==="

input int max_pending_orders = 10;              // MAX 2 pending (1 buy + 1 sell)

input int swing_search_bars = 10;              // Only check last 10 bars for swings

input double min_order_distance_points = 50;   // Min 5 pips between orders

input group "=== Time Filter ==="

enum StartHourEnum {

   Inactive = 0,

   _0100 = 1, _0200 = 2, _0300 = 3, _0400 = 4, _0500 = 5, _0600 = 6,

   _0700 = 7, _0800 = 8, _0900 = 9, _1000 = 10, _1100 = 11, _1200 = 12,

   _1300 = 13, _1400 = 14, _1500 = 15, _1600 = 16, _1700 = 17, _1800 = 18,

   _1900 = 19, _2000 = 20, _2100 = 21, _2200 = 22, _2300 = 23

};

input StartHourEnum start_hour = Inactive;

input StartHourEnum end_hour = Inactive;

input group "=== Order Settings ==="

input int bars_lookback = 3;

input int order_distance_points = 5;

input int expiration_bars = 100;

input group "=== Filters ==="

input bool enable_news_filter = false;

input string news_keywords = "NFP,ECB,FOMC,BOJ";

input int news_buffer_minutes = 30;

input string currencies = "USD,EUR,GBP,JPY";

input bool enable_rsi_filter = false;

input ENUM_TIMEFRAMES rsi_tf = PERIOD_H1;

input int rsi_period = 14;

input double rsi_upper = 80.0;

input double rsi_lower = 20.0;

input bool enable_ma_filter = false;

input ENUM_TIMEFRAMES ma_tf = PERIOD_H4;

input int ma_period = 200;

input double ma_threshold_percent = 5.0;

input group "=== Trend / Chop Filter ==="
input bool enable_trend_filter = true;
input ENUM_TIMEFRAMES trend_tf = PERIOD_M5;
input int adx_period = 14;
input double min_adx = 25.0;
input int fast_ema_period = 20;
input int slow_ema_period = 50;
input int ema_slope_lookback = 5;
input double min_ema_slope_atr = 0.20;
input int atr_period = 14;
input int atr_baseline_bars = 20;
input double min_atr_ratio = 1.10;
input int trend_confirm_bars = 2;

//--- Globals

int rsi_handle = INVALID_HANDLE;

int ma_handle = INVALID_HANDLE;
int adx_handle = INVALID_HANDLE;
int fast_ema_handle = INVALID_HANDLE;
int slow_ema_handle = INVALID_HANDLE;
int atr_handle = INVALID_HANDLE;

double order_distance_point = 0;

datetime last_bar_time = 0;

//+------------------------------------------------------------------+

//| Init                                                             |

//+------------------------------------------------------------------+

int OnInit() {

   trade.SetExpertMagicNumber(magic_number);

   trade.SetDeviationInPoints(10);

   trade.SetTypeFilling(ORDER_FILLING_FOK);

   if (enable_rsi_filter) rsi_handle = iRSI(_Symbol, rsi_tf, rsi_period, PRICE_CLOSE);

   if (enable_ma_filter) ma_handle = iMA(_Symbol, ma_tf, ma_period, 0, MODE_SMA, PRICE_CLOSE);
  if (enable_trend_filter) {
     adx_handle = iADX(_Symbol, trend_tf, adx_period);
     fast_ema_handle = iMA(_Symbol, trend_tf, fast_ema_period, 0, MODE_EMA, PRICE_CLOSE);
     slow_ema_handle = iMA(_Symbol, trend_tf, slow_ema_period, 0, MODE_EMA, PRICE_CLOSE);
     atr_handle = iATR(_Symbol, trend_tf, atr_period);
  }

   if ((enable_rsi_filter && rsi_handle == INVALID_HANDLE) ||
      (enable_ma_filter && ma_handle == INVALID_HANDLE) ||
      (enable_trend_filter && (adx_handle == INVALID_HANDLE || fast_ema_handle == INVALID_HANDLE ||
                               slow_ema_handle == INVALID_HANDLE || atr_handle == INVALID_HANDLE))) {

      Print("Indicator init failed");

      return INIT_FAILED;

   }

   order_distance_point = order_distance_points * _Point;

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);

   Print("🚀 EA Init [BULK FIX]: Symbol=", _Symbol, " Balance=$", balance,

         " | MAX PENDING=", max_pending_orders, " | Swing Search=", swing_search_bars, " bars",

         " | Min Distance=", min_order_distance_points, " pts");

   return INIT_SUCCEEDED;

}

//+------------------------------------------------------------------+

//| Deinit                                                           |

//+------------------------------------------------------------------+

void OnDeinit(const int reason) {

  if (rsi_handle != INVALID_HANDLE) IndicatorRelease(rsi_handle);

  if (ma_handle != INVALID_HANDLE) IndicatorRelease(ma_handle);
  if (adx_handle != INVALID_HANDLE) IndicatorRelease(adx_handle);
  if (fast_ema_handle != INVALID_HANDLE) IndicatorRelease(fast_ema_handle);
  if (slow_ema_handle != INVALID_HANDLE) IndicatorRelease(slow_ema_handle);
  if (atr_handle != INVALID_HANDLE) IndicatorRelease(atr_handle);

}

//+------------------------------------------------------------------+

//| Tick                                                             |

//+------------------------------------------------------------------+

void OnTick() {

   if (!IsWithinTradingHours()) {

      if (OrdersTotal() > 0) CloseAllPendingOrders();

      return;

   }

   TrailStop();

   if (!IsNewBar()) return;

   Print("━━━ New Bar Check ━━━");

   // Check order count FIRST

   int current_orders = CountMyPendingOrders();

   Print("Current pending orders: ", current_orders, "/", max_pending_orders);

   if (current_orders >= max_pending_orders) {

      Print("⚠️ Max pending orders reached - skipping new orders");

      return;

   }

   // Filters

   bool filter_active = false;

   string filter_reason = "";

   if (enable_news_filter && IsNewsTime()) { filter_active = true; filter_reason = "News"; }

   if (enable_rsi_filter && IsRSIExtreme()) { filter_active = true; filter_reason = "RSI"; }

   if (enable_ma_filter && IsMADeviationTooHigh()) { filter_active = true; filter_reason = "MA"; }

   if (filter_active) {

      Print("❌ Filter active: ", filter_reason);

      CloseAllPendingOrders();

      return;

   }

   int trend_direction = 0;
  if (enable_trend_filter) {
     trend_direction = GetTrendDirection();
     if (trend_direction == 0) {
        Print("⛔ Trend filter: CHOP / weak movement - no new orders");
        CloseAllPendingOrders();
        return;
     }
     Print("✅ Trend filter: ", trend_direction > 0 ? "UPTREND" : "DOWNTREND");
  }

  // Find ONLY RECENT swings (not entire history)

   double recent_high = FindMostRecentSwingHigh();

   double recent_low = FindMostRecentSwingLow();

   Print("Recent Swing High: ", (recent_high > 0 ? DoubleToString(recent_high, _Digits) : "None"));

   Print("Recent Swing Low: ", (recent_low > 0 ? DoubleToString(recent_low, _Digits) : "None"));

   // Only place orders if we don't have existing ones in that direction

   if (trend_direction >= 0 && recent_high > 0 && !HasBuyStopOrder()) {

      double buy_entry = recent_high + order_distance_point;

      if (!IsTooCloseToExistingOrder(buy_entry)) {

         SendBuyOrder(buy_entry);

      } else {

         Print("⚠️ Buy entry too close to existing order - skipped");

      }

   }

   if (trend_direction <= 0 && recent_low > 0 && !HasSellStopOrder()) {

      double sell_entry = recent_low - order_distance_point;

      if (!IsTooCloseToExistingOrder(sell_entry)) {

         SendSellOrder(sell_entry);

      } else {

         Print("⚠️ Sell entry too close to existing order - skipped");

      }

   }

}

//+------------------------------------------------------------------+

//| Count MY Pending Orders                                          |

//+------------------------------------------------------------------+

int CountMyPendingOrders() {

   int count = 0;

   for (int i = OrdersTotal() - 1; i >= 0; i--) {

      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) {

         count++;

      }

   }

   return count;

}

//+------------------------------------------------------------------+

//| Check if Buy Stop Already Exists                                 |

//+------------------------------------------------------------------+

bool HasBuyStopOrder() {

   for (int i = OrdersTotal() - 1; i >= 0; i--) {

      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) {

         if (order.Type() == ORDER_TYPE_BUY_STOP) return true;

      }

   }

   return false;

}

//+------------------------------------------------------------------+

//| Check if Sell Stop Already Exists                                |

//+------------------------------------------------------------------+

bool HasSellStopOrder() {

   for (int i = OrdersTotal() - 1; i >= 0; i--) {

      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) {

         if (order.Type() == ORDER_TYPE_SELL_STOP) return true;

      }

   }

   return false;

}

//+------------------------------------------------------------------+

//| Check if Price Too Close to Existing Orders                      |

//+------------------------------------------------------------------+

bool IsTooCloseToExistingOrder(double price) {

   double min_dist = min_order_distance_points * _Point;

   for (int i = OrdersTotal() - 1; i >= 0; i--) {

      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) {

         double existing_price = order.PriceOpen();

         if (MathAbs(price - existing_price) < min_dist) {

            return true;

         }

      }

   }

   return false;

}

//+------------------------------------------------------------------+

//| Trend / Chop Filter                                             |
//+------------------------------------------------------------------+
//| ADX = directional strength, EMA slope = direction, ATR ratio =  |
//| whether current movement is elevated versus its recent baseline. |
//+------------------------------------------------------------------+
int GetTrendDirection()
{
   int need = MathMax(2, trend_confirm_bars);
   int slope_need = MathMax(ema_slope_lookback + need + 1, 8);
   double adx[], plus_di[], minus_di[], fast_ema[], slow_ema[], atr[];
   ArrayResize(adx, need); ArrayResize(plus_di, need); ArrayResize(minus_di, need);
   ArrayResize(fast_ema, slope_need); ArrayResize(slow_ema, need); ArrayResize(atr, atr_baseline_bars + 1);

   if (CopyBuffer(adx_handle, 0, 1, need, adx) != need) return 0;
   if (CopyBuffer(adx_handle, 1, 1, need, plus_di) != need) return 0;
   if (CopyBuffer(adx_handle, 2, 1, need, minus_di) != need) return 0;
   if (CopyBuffer(fast_ema_handle, 0, 1, slope_need, fast_ema) != slope_need) return 0;
   if (CopyBuffer(slow_ema_handle, 0, 1, need, slow_ema) != need) return 0;
   if (CopyBuffer(atr_handle, 0, 1, atr_baseline_bars + 1, atr) != atr_baseline_bars + 1) return 0;

   int newest = need - 1, fast_newest = slope_need - 1;
   double current_atr = atr[atr_baseline_bars], baseline_atr = 0.0;
   for (int i=0; i<atr_baseline_bars; i++) baseline_atr += atr[i];
   baseline_atr /= atr_baseline_bars;
   if (baseline_atr <= 0.0 || current_atr <= 0.0) return 0;
   double atr_ratio = current_atr / baseline_atr;
   if (atr_ratio < min_atr_ratio) return 0;

   double slope = fast_ema[fast_newest] - fast_ema[fast_newest - ema_slope_lookback];
   double slope_atr = MathAbs(slope) / current_atr;
   bool up_confirmed=true, down_confirmed=true;
   for (int i=0; i<need; i++) {
      int a=need-1-i, f=fast_newest-i;
      if (adx[a] < min_adx || plus_di[a] <= minus_di[a] || fast_ema[f] <= slow_ema[a]) up_confirmed=false;
      if (adx[a] < min_adx || minus_di[a] <= plus_di[a] || fast_ema[f] >= slow_ema[a]) down_confirmed=false;
   }
   bool slope_up=(slope>0.0 && slope_atr>=min_ema_slope_atr);
   bool slope_down=(slope<0.0 && slope_atr>=min_ema_slope_atr);
   Print("Trend diagnostics | ADX=",DoubleToString(adx[newest],2)," ATR ratio=",DoubleToString(atr_ratio,2),
         " EMA slope/ATR=",DoubleToString(slope_atr,2)," +DI=",DoubleToString(plus_di[newest],2),
         " -DI=",DoubleToString(minus_di[newest],2));
   if (up_confirmed && slope_up) return 1;
   if (down_confirmed && slope_down) return -1;
   return 0;
}

//| Find MOST RECENT Swing High (FIXED - Only Recent Bars)          |

//+------------------------------------------------------------------+

double FindMostRecentSwingHigh() {

   int n = bars_lookback / 2 + 1;

   int total_bars = iBars(_Symbol, timeframe);

   if (total_bars < 2*n + 1) return -1;

   // KEY FIX: Only check recent bars (swing_search_bars), not entire history

   int max_shift = MathMin(swing_search_bars, total_bars - n);

   for (int shift = n; shift < max_shift; shift++) {

      int start = shift - n;

      if (start < 0) continue;

      int count = 2 * n + 1;

      int highest_idx = iHighest(_Symbol, timeframe, MODE_HIGH, count, start);

      if (highest_idx == shift) {

         double high_val = iHigh(_Symbol, timeframe, shift);

         Print("📈 Swing HIGH found at bar ", shift, ": ", DoubleToString(high_val, _Digits));

         return high_val;  // Return FIRST (most recent) swing found

      }

   }

   return -1;

}

//+------------------------------------------------------------------+

//| Find MOST RECENT Swing Low (FIXED - Only Recent Bars)           |

//+------------------------------------------------------------------+

double FindMostRecentSwingLow() {

   int n = bars_lookback / 2 + 1;

   int total_bars = iBars(_Symbol, timeframe);

   if (total_bars < 2*n + 1) return -1;

   // KEY FIX: Only check recent bars

   int max_shift = MathMin(swing_search_bars, total_bars - n);

   for (int shift = n; shift < max_shift; shift++) {

      int start = shift - n;

      if (start < 0) continue;

      int count = 2 * n + 1;

      int lowest_idx = iLowest(_Symbol, timeframe, MODE_LOW, count, start);

      if (lowest_idx == shift) {

         double low_val = iLow(_Symbol, timeframe, shift);

         Print("📉 Swing LOW found at bar ", shift, ": ", DoubleToString(low_val, _Digits));

         return low_val;  // Return FIRST (most recent) swing found

      }

   }

   return -1;

}

//+------------------------------------------------------------------+

//| New Bar                                                          |

//+------------------------------------------------------------------+

bool IsNewBar() {

   datetime curr_time = iTime(_Symbol, timeframe, 0);

   if (last_bar_time != curr_time) {

      last_bar_time = curr_time;

      return true;

   }

   return false;

}

//+------------------------------------------------------------------+

//| Buy Stop                                                         |

//+------------------------------------------------------------------+

void SendBuyOrder(double entry) {

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   if (ask >= entry) {

      Print("⚠️ Buy breakout already hit - skipping");

      return;

   }

   double sl = entry - SL_points * _Point;

   double tp = entry + TP_points * _Point;

   double lots = CalculateLotSize(SL_points * _Point);

   lots = MathMin(lots, max_lots);

   double margin_req = 0;

   if (!OrderCalcMargin(ORDER_TYPE_BUY_STOP, _Symbol, lots, entry, margin_req)) {

      Print("❌ Margin calc failed");

      return;

   }

   double free_marg = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if (margin_req > free_marg * 0.5) {

      Print("❌ Insufficient margin: Need=$", NormalizeDouble(margin_req, 2), " Free=$", NormalizeDouble(free_marg, 2));

      return;

   }

   datetime exp = iTime(_Symbol, timeframe, 0) + expiration_bars * PeriodSeconds(timeframe);

   if (trade.BuyStop(lots, entry, _Symbol, sl, tp, ORDER_TIME_SPECIFIED, exp, comment_str)) {

      Print("✅ BUY STOP PLACED: Entry=", DoubleToString(entry, _Digits),

            " Lots=", NormalizeDouble(lots, 2), " SL=", DoubleToString(sl, _Digits));

   } else {

      Print("❌ BUY STOP FAILED: ", trade.ResultRetcodeDescription());

   }

}

//+------------------------------------------------------------------+

//| Sell Stop                                                        |

//+------------------------------------------------------------------+

void SendSellOrder(double entry) {

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   if (bid <= entry) {

      Print("⚠️ Sell breakout already hit - skipping");

      return;

   }

   double sl = entry + SL_points * _Point;

   double tp = entry - TP_points * _Point;

   double lots = CalculateLotSize(SL_points * _Point);

   lots = MathMin(lots, max_lots);

   double margin_req = 0;

   if (!OrderCalcMargin(ORDER_TYPE_SELL_STOP, _Symbol, lots, entry, margin_req)) {

      Print("❌ Margin calc failed");

      return;

   }

   double free_marg = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if (margin_req > free_marg * 0.5) {

      Print("❌ Insufficient margin: Need=$", NormalizeDouble(margin_req, 2), " Free=$", NormalizeDouble(free_marg, 2));

      return;

   }

   datetime exp = iTime(_Symbol, timeframe, 0) + expiration_bars * PeriodSeconds(timeframe);

   if (trade.SellStop(lots, entry, _Symbol, sl, tp, ORDER_TIME_SPECIFIED, exp, comment_str)) {

      Print("✅ SELL STOP PLACED: Entry=", DoubleToString(entry, _Digits),

            " Lots=", NormalizeDouble(lots, 2), " SL=", DoubleToString(sl, _Digits));

   } else {

      Print("❌ SELL STOP FAILED: ", trade.ResultRetcodeDescription());

   }

}

//+------------------------------------------------------------------+

//| Trail Stop                                                       |

//+------------------------------------------------------------------+

void TrailStop() {

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   for (int i = PositionsTotal() - 1; i >= 0; i--) {

      if (!pos.SelectByIndex(i)) continue;

      if (pos.Symbol() != _Symbol || pos.Magic() != magic_number) continue;

      if (pos.PositionType() == POSITION_TYPE_BUY) {

         double profit = bid - pos.PriceOpen();

         if (profit > TSL_trigger_points * _Point) {

            double new_sl = bid - TSL_points * _Point;

            if (new_sl > pos.StopLoss() + _Point) {

               if (trade.PositionModify(pos.Ticket(), new_sl, pos.TakeProfit())) {

                  Print("🔄 Trail BUY: New SL=", DoubleToString(new_sl, _Digits));

               }

            }

         }

      } else {

         double profit = pos.PriceOpen() - ask;

         if (profit > TSL_trigger_points * _Point) {

            double new_sl = ask + TSL_points * _Point;

            if (pos.StopLoss() == 0 || new_sl < pos.StopLoss() - _Point) {

               if (trade.PositionModify(pos.Ticket(), new_sl, pos.TakeProfit())) {

                  Print("🔄 Trail SELL: New SL=", DoubleToString(new_sl, _Digits));

               }

            }

         }

      }

   }

}

//+------------------------------------------------------------------+

//| Lot Size                                                         |

//+------------------------------------------------------------------+

double CalculateLotSize(double risk_dist) {

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);

   double risk_amt = balance * (risk_percent / 100.0);

   double tick_val = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);

   if (tick_val == 0) tick_val = 1.0;

   double sl_points = risk_dist / _Point;

   double lots = risk_amt / (sl_points * tick_val);

   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);

   double max_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   lots = MathMax(min_lot, MathMin(max_lot, MathRound(lots / step) * step));

   return lots;

}

//+------------------------------------------------------------------+

//| Time Filter                                                      |

//+------------------------------------------------------------------+

bool IsWithinTradingHours() {

   MqlDateTime dt;

   TimeToStruct(TimeCurrent(), dt);

   int curr_h = dt.hour;

   int s = (int)start_hour;

   int e = (int)end_hour;

   if (s == 0 || e == 0) return true;

   return (s <= curr_h && curr_h <= e) || (s > e);

}

//+------------------------------------------------------------------+

//| News                                                             |

//+------------------------------------------------------------------+

bool IsNewsTime() {

   if (MQLInfoInteger(MQL_TESTER)) return false;

   return false;

}

//+------------------------------------------------------------------+

//| RSI                                                              |

//+------------------------------------------------------------------+

bool IsRSIExtreme() {

   double rsi[1];

   if (CopyBuffer(rsi_handle, 0, 0, 1, rsi) != 1) return false;

   return (rsi[0] > rsi_upper || rsi[0] < rsi_lower);

}

//+------------------------------------------------------------------+

//| MA                                                               |

//+------------------------------------------------------------------+

bool IsMADeviationTooHigh() {

   double ma[1];

   if (CopyBuffer(ma_handle, 0, 0, 1, ma) != 1) return false;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   double dev = MathAbs((ask - ma[0]) / ma[0]) * 100;

   bool too_far = (dev > ma_threshold_percent);

   if (too_far) Print("MA dev: ", NormalizeDouble(dev, 4), "% > ", ma_threshold_percent, "%");

   return too_far;

}

//+------------------------------------------------------------------+

//| Close Pendings                                                   |

//+------------------------------------------------------------------+

void CloseAllPendingOrders() {

   int closed = 0;

   for (int i = OrdersTotal() - 1; i >= 0; i--) {

      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == magic_number) {

         if (trade.OrderDelete(order.Ticket())) closed++;

      }

   }

   if (closed > 0) Print("🗑️ Closed ", closed, " pending orders");

}

