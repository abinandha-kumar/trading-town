//+------------------------------------------------------------------+
//| ScalpingBreakoutEA_Fixed5_V2.mq5                                 |
//| Execution-hardened version of the Fixed5 swing-breakout EA       |
//|                                                                  |
//| Core strategy preserved:                                         |
//|   - Confirmed recent swing high -> BUY STOP above it             |
//|   - Confirmed recent swing low  -> SELL STOP below it            |
//|   - Up to one pending order per direction (max 2 total)          |
//|   - Broker-side SL/TP                                             |
//|                                                                  |
//| V2 fixes:                                                        |
//|   - Broker-aware filling policy                                  |
//|   - Real SL monetary-risk calculation via OrderCalcProfit()      |
//|   - Never silently force min lot when it violates risk           |
//|   - Spread filter                                                 |
//|   - Optional ATR abnormal-volatility filter                      |
//|   - Latest-swing pending refresh                                  |
//|   - Optional OCO                                                  |
//|   - Pending-order expiry                                          |
//|   - Daily equity-loss and consecutive-loss kill switches         |
//|   - Stop/freeze-level validation                                  |
//|   - Detailed execution diagnostics                                |
//+------------------------------------------------------------------+
#property strict
#property version   "2.00"

#include <Trade/Trade.mqh>

CTrade trade;

//--------------------------- Inputs ---------------------------------
input group "=== Core Strategy ==="
input double risk_percent                 = 1.0;
input int    TP_points                    = 200;
input int    SL_points                    = 200;
input ENUM_TIMEFRAMES timeframe            = PERIOD_M5;
input int    bars_lookback                = 3;
input int    swing_search_bars            = 10;
input int    order_distance_points        = 20;
input int    expiration_bars              = 20;
input int    max_pending_orders            = 2;
input double max_lots                     = 1.0;
input long   magic_number                 = 12345;
input string comment_str                  = "Scalping Robot V2";

input group "=== Execution Protection ==="
input bool   enable_spread_filter         = true;
input int    max_spread_points            = 15;
input double max_spread_to_buffer_ratio   = 0.50;
input int    deviation_points             = 10;
input bool   refresh_to_latest_swing      = true;
input int    refresh_threshold_points     = 5;
input bool   enable_oco                   = false;

input group "=== Volatility Protection ==="
input bool   enable_atr_filter            = true;
input ENUM_TIMEFRAMES atr_timeframe        = PERIOD_M5;
input int    atr_period                   = 14;
input double max_atr_points               = 0.0;
input double max_atr_multiplier            = 3.0;
input int    atr_baseline_bars             = 50;

input group "=== Trailing Stop ==="
input bool   enable_trailing              = true;
input int    TSL_trigger_points            = 30;
input int    TSL_points                   = 20;
input int    trail_step_points             = 5;

input group "=== Risk / Account Protection ==="
input bool   skip_if_min_lot_exceeds_risk = true;
input double max_daily_loss_percent       = 5.0;
input int    max_consecutive_losses       = 5;
input bool   close_pending_on_kill        = true;

input group "=== Trading Hours ==="
input int    start_hour                   = -1;
input int    end_hour                     = -1;

input group "=== Filters intentionally OFF ==="
input bool   enable_news_filter           = false;

//--------------------------- Globals --------------------------------
datetime last_bar_time = 0;
datetime day_key = 0;
double   day_start_equity = 0.0;
int      consecutive_losses = 0;
bool     trading_killed = false;
int      atr_handle = INVALID_HANDLE;

//--------------------------- Utilities -------------------------------
datetime DayKey(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   dt.hour = 0;
   dt.min = 0;
   dt.sec = 0;
   return StructToTime(dt);
}

bool IsNewBar()
{
   datetime t = iTime(_Symbol, timeframe, 0);
   if(t == 0) return false;
   if(t != last_bar_time)
   {
      last_bar_time = t;
      return true;
   }
   return false;
}

bool IsWithinTradingHours()
{
   if(start_hour < 0 || end_hour < 0) return true;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);

   if(start_hour == end_hour) return true;
   if(start_hour < end_hour)
      return (dt.hour >= start_hour && dt.hour <= end_hour);

   return (dt.hour >= start_hour || dt.hour <= end_hour);
}

double CurrentSpreadPoints()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(bid <= 0 || ask <= 0 || _Point <= 0) return DBL_MAX;
   return (ask - bid) / _Point;
}

bool SpreadOK()
{
   if(!enable_spread_filter) return true;

   double spread_points = CurrentSpreadPoints();
   double buffer_points = MathMax(1.0, (double)order_distance_points);

   if(spread_points > max_spread_points) return false;
   if(spread_points > buffer_points * max_spread_to_buffer_ratio) return false;

   return true;
}

double ATRCurrent()
{
   if(atr_handle == INVALID_HANDLE) return 0.0;

   double a[1];
   if(CopyBuffer(atr_handle, 0, 0, 1, a) != 1) return 0.0;
   return a[0];
}

double ATRBaseline()
{
   if(atr_handle == INVALID_HANDLE || atr_baseline_bars < 5)
      return 0.0;

   double values[];
   ArrayResize(values, atr_baseline_bars);

   int copied = CopyBuffer(atr_handle, 0, 1, atr_baseline_bars, values);
   if(copied < 5) return 0.0;

   double sum = 0.0;
   for(int i = 0; i < copied; i++)
      sum += values[i];

   return sum / copied;
}

bool VolatilityOK()
{
   if(!enable_atr_filter) return true;

   double atr = ATRCurrent();
   if(atr <= 0) return true;

   if(max_atr_points > 0.0 && atr / _Point > max_atr_points)
      return false;

   double base = ATRBaseline();
   if(base > 0.0 && atr > base * max_atr_multiplier)
      return false;

   return true;
}

bool TradingAllowed()
{
   if(trading_killed) return false;
   if(!IsWithinTradingHours()) return false;

   if(max_daily_loss_percent > 0.0 && day_start_equity > 0.0)
   {
      double eq = AccountInfoDouble(ACCOUNT_EQUITY);
      double dd = (day_start_equity - eq) / day_start_equity * 100.0;
      if(dd >= max_daily_loss_percent) return false;
   }

   if(max_consecutive_losses > 0 &&
      consecutive_losses >= max_consecutive_losses)
      return false;

   return true;
}

void UpdateDayState()
{
   datetime now_key = DayKey(TimeCurrent());

   if(day_key != now_key)
   {
      day_key = now_key;
      day_start_equity = AccountInfoDouble(ACCOUNT_EQUITY);
      consecutive_losses = 0;
      trading_killed = false;

      Print("=== New trading day. Start equity = ",
            DoubleToString(day_start_equity, 2), " ===");
   }

   if(max_daily_loss_percent > 0.0 && day_start_equity > 0.0)
   {
      double eq = AccountInfoDouble(ACCOUNT_EQUITY);
      double dd = (day_start_equity - eq) / day_start_equity * 100.0;

      if(dd >= max_daily_loss_percent && !trading_killed)
      {
         trading_killed = true;
         Print("RISK KILL: daily equity loss reached ",
               DoubleToString(dd, 2), "%");

         if(close_pending_on_kill)
            DeleteAllPendingOrders();
      }
   }
}

double NormalizeVolumeDown(double lots)
{
   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double max_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(step <= 0.0) return 0.0;
   if(lots > max_lot) lots = max_lot;

   double steps = MathFloor((lots + 1e-12) / step);
   double v = steps * step;

   if(v < min_lot) return 0.0;

   int vol_digits = 0;
   if(step < 1.0)
      vol_digits = (int)MathCeil(-MathLog10(step));

   return NormalizeDouble(v, vol_digits);
}

bool LossAtSLPerLot(ENUM_ORDER_TYPE order_type,
                    double entry,
                    double sl,
                    double &loss_per_lot)
{
   loss_per_lot = 0.0;

   ENUM_ORDER_TYPE calc_type =
      (order_type == ORDER_TYPE_BUY_STOP ||
       order_type == ORDER_TYPE_BUY)
      ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;

   double profit = 0.0;

   if(!OrderCalcProfit(calc_type, _Symbol, 1.0, entry, sl, profit))
      return false;

   loss_per_lot = MathAbs(profit);
   return (loss_per_lot > 0.0);
}

double CalculateRiskLots(ENUM_ORDER_TYPE order_type,
                         double entry,
                         double sl,
                         bool &risk_valid,
                         double &actual_min_lot_risk)
{
   risk_valid = false;
   actual_min_lot_risk = 0.0;

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double risk_money = balance * risk_percent / 100.0;

   if(risk_money <= 0.0) return 0.0;

   double loss_per_lot = 0.0;
   if(!LossAtSLPerLot(order_type, entry, sl, loss_per_lot))
   {
      Print("RISK: OrderCalcProfit failed. No trade.");
      return 0.0;
   }

   double min_lot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   actual_min_lot_risk = loss_per_lot * min_lot;

   double raw_lots = risk_money / loss_per_lot;

   if(raw_lots < min_lot)
   {
      if(skip_if_min_lot_exceeds_risk)
      {
         Print("RISK BLOCK: target=$", DoubleToString(risk_money, 2),
               " but minimum lot ", DoubleToString(min_lot, 2),
               " would risk about $",
               DoubleToString(actual_min_lot_risk, 2));
         return 0.0;
      }
      raw_lots = min_lot;
   }

   double lots = NormalizeVolumeDown(MathMin(raw_lots, max_lots));
   if(lots <= 0.0) return 0.0;

   double actual_risk = loss_per_lot * lots;

   if(skip_if_min_lot_exceeds_risk &&
      actual_risk > risk_money * 1.000001)
   {
      Print("RISK BLOCK: actual=$", DoubleToString(actual_risk, 2),
            " > target=$", DoubleToString(risk_money, 2));
      return 0.0;
   }

   risk_valid = true;

   Print("RISK: balance=$", DoubleToString(balance, 2),
         " target=$", DoubleToString(risk_money, 2),
         " loss/lot=$", DoubleToString(loss_per_lot, 2),
         " lots=", DoubleToString(lots, 2),
         " actual=$", DoubleToString(actual_risk, 2));

   return lots;
}

bool MarginOK(ENUM_ORDER_TYPE type, double lots, double entry)
{
   double margin = 0.0;
   if(!OrderCalcMargin(type, _Symbol, lots, entry, margin))
   {
      Print("MARGIN: OrderCalcMargin failed.");
      return false;
   }

   double free_margin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if(margin > free_margin * 0.70)
   {
      Print("MARGIN BLOCK: required=$", DoubleToString(margin, 2),
            " free=$", DoubleToString(free_margin, 2));
      return false;
   }

   return true;
}

double MinStopDistancePrice()
{
   long stops_level = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   long freeze_level = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   long points = MathMax(stops_level, freeze_level);
   return (double)points * _Point;
}

bool ValidPendingDistance(ENUM_ORDER_TYPE type, double entry)
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double min_dist = MinStopDistancePrice();

   if(type == ORDER_TYPE_BUY_STOP)
      return (entry - ask) >= min_dist;

   if(type == ORDER_TYPE_SELL_STOP)
      return (bid - entry) >= min_dist;

   return false;
}

//----------------------- Swing detection -----------------------------
double FindSwingHigh()
{
   int n = MathMax(1, bars_lookback / 2 + 1);
   int total = iBars(_Symbol, timeframe);

   if(total < 2*n + 5) return 0.0;

   int max_shift = MathMin(swing_search_bars, total - n - 1);

   for(int shift = n + 1; shift <= max_shift; shift++)
   {
      int start = shift - n;
      int count = 2*n + 1;

      int idx = iHighest(_Symbol, timeframe, MODE_HIGH, count, start);

      if(idx == shift)
         return iHigh(_Symbol, timeframe, shift);
   }

   return 0.0;
}

double FindSwingLow()
{
   int n = MathMax(1, bars_lookback / 2 + 1);
   int total = iBars(_Symbol, timeframe);

   if(total < 2*n + 5) return 0.0;

   int max_shift = MathMin(swing_search_bars, total - n - 1);

   for(int shift = n + 1; shift <= max_shift; shift++)
   {
      int start = shift - n;
      int count = 2*n + 1;

      int idx = iLowest(_Symbol, timeframe, MODE_LOW, count, start);

      if(idx == shift)
         return iLow(_Symbol, timeframe, shift);
   }

   return 0.0;
}

//----------------------- Pending-order helpers -----------------------
bool IsOurPendingType(ENUM_ORDER_TYPE type)
{
   return (type == ORDER_TYPE_BUY_STOP ||
           type == ORDER_TYPE_SELL_STOP);
}

int CountOurPending()
{
   int count = 0;

   for(int i = OrdersTotal()-1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;

      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((long)OrderGetInteger(ORDER_MAGIC) != magic_number) continue;

      ENUM_ORDER_TYPE type =
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);

      if(IsOurPendingType(type))
         count++;
   }

   return count;
}

ulong FindOurPending(ENUM_ORDER_TYPE type)
{
   for(int i = OrdersTotal()-1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;

      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((long)OrderGetInteger(ORDER_MAGIC) != magic_number) continue;

      ENUM_ORDER_TYPE t =
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);

      if(t == type)
         return ticket;
   }

   return 0;
}

double PendingPrice(ulong ticket)
{
   if(ticket == 0 || !OrderSelect(ticket))
      return 0.0;

   return OrderGetDouble(ORDER_PRICE_OPEN);
}

bool DeletePending(ulong ticket)
{
   if(ticket == 0) return true;

   ResetLastError();

   if(!trade.OrderDelete(ticket))
   {
      Print("DELETE FAILED ticket=", ticket,
            " retcode=", trade.ResultRetcode(),
            " ", trade.ResultRetcodeDescription(),
            " lastError=", GetLastError());
      return false;
   }

   Print("Deleted pending ticket=", ticket);
   return true;
}

void DeleteAllPendingOrders()
{
   for(int i = OrdersTotal()-1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;

      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((long)OrderGetInteger(ORDER_MAGIC) != magic_number) continue;

      ENUM_ORDER_TYPE type =
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);

      if(IsOurPendingType(type))
         DeletePending(ticket);
   }
}

bool PlaceBuyStop(double entry)
{
   if(!ValidPendingDistance(ORDER_TYPE_BUY_STOP, entry))
   {
      Print("BUY BLOCK: entry too close to current price/stop level.");
      return false;
   }

   double sl = NormalizeDouble(entry - SL_points * _Point, _Digits);
   double tp = NormalizeDouble(entry + TP_points * _Point, _Digits);

   bool risk_ok = false;
   double min_lot_risk = 0.0;

   double lots = CalculateRiskLots(ORDER_TYPE_BUY_STOP,
                                   entry, sl,
                                   risk_ok, min_lot_risk);

   if(!risk_ok || lots <= 0.0) return false;
   if(!MarginOK(ORDER_TYPE_BUY_STOP, lots, entry)) return false;

   datetime exp = 0;
   if(expiration_bars > 0)
      exp = TimeCurrent() + expiration_bars * PeriodSeconds(timeframe);

   trade.SetTypeFillingBySymbol(_Symbol);
   ResetLastError();

   bool ok = trade.BuyStop(
      lots,
      NormalizeDouble(entry, _Digits),
      _Symbol,
      sl,
      tp,
      (expiration_bars > 0 ? ORDER_TIME_SPECIFIED : ORDER_TIME_GTC),
      exp,
      comment_str
   );

   if(!ok)
   {
      Print("BUY STOP FAILED retcode=", trade.ResultRetcode(),
            " ", trade.ResultRetcodeDescription(),
            " lastError=", GetLastError());
      return false;
   }

   Print("BUY STOP placed ticket=", trade.ResultOrder(),
         " entry=", DoubleToString(entry, _Digits),
         " lots=", DoubleToString(lots, 2),
         " SL=", DoubleToString(sl, _Digits),
         " TP=", DoubleToString(tp, _Digits),
         " spreadPts=", DoubleToString(CurrentSpreadPoints(), 1));

   return true;
}

bool PlaceSellStop(double entry)
{
   if(!ValidPendingDistance(ORDER_TYPE_SELL_STOP, entry))
   {
      Print("SELL BLOCK: entry too close to current price/stop level.");
      return false;
   }

   double sl = NormalizeDouble(entry + SL_points * _Point, _Digits);
   double tp = NormalizeDouble(entry - TP_points * _Point, _Digits);

   bool risk_ok = false;
   double min_lot_risk = 0.0;

   double lots = CalculateRiskLots(ORDER_TYPE_SELL_STOP,
                                   entry, sl,
                                   risk_ok, min_lot_risk);

   if(!risk_ok || lots <= 0.0) return false;
   if(!MarginOK(ORDER_TYPE_SELL_STOP, lots, entry)) return false;

   datetime exp = 0;
   if(expiration_bars > 0)
      exp = TimeCurrent() + expiration_bars * PeriodSeconds(timeframe);

   trade.SetTypeFillingBySymbol(_Symbol);
   ResetLastError();

   bool ok = trade.SellStop(
      lots,
      NormalizeDouble(entry, _Digits),
      _Symbol,
      sl,
      tp,
      (expiration_bars > 0 ? ORDER_TIME_SPECIFIED : ORDER_TIME_GTC),
      exp,
      comment_str
   );

   if(!ok)
   {
      Print("SELL STOP FAILED retcode=", trade.ResultRetcode(),
            " ", trade.ResultRetcodeDescription(),
            " lastError=", GetLastError());
      return false;
   }

   Print("SELL STOP placed ticket=", trade.ResultOrder(),
         " entry=", DoubleToString(entry, _Digits),
         " lots=", DoubleToString(lots, 2),
         " SL=", DoubleToString(sl, _Digits),
         " TP=", DoubleToString(tp, _Digits),
         " spreadPts=", DoubleToString(CurrentSpreadPoints(), 1));

   return true;
}

bool RefreshPending(ENUM_ORDER_TYPE type, double desired_entry)
{
   ulong ticket = FindOurPending(type);

   if(ticket == 0) return false;

   double old_entry = PendingPrice(ticket);
   if(old_entry <= 0.0) return false;

   double diff_points =
      MathAbs(desired_entry - old_entry) / _Point;

   if(!refresh_to_latest_swing ||
      diff_points < refresh_threshold_points)
      return true;

   Print("Refreshing ",
         (type == ORDER_TYPE_BUY_STOP ? "BUY" : "SELL"),
         " STOP: old=", DoubleToString(old_entry, _Digits),
         " new=", DoubleToString(desired_entry, _Digits));

   if(!DeletePending(ticket))
      return true;

   return false;
}

//----------------------- Trailing -----------------------------------
void TrailPositions()
{
   if(!enable_trailing) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   for(int i = PositionsTotal()-1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != magic_number) continue;

      ENUM_POSITION_TYPE type =
         (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

      double open = PositionGetDouble(POSITION_PRICE_OPEN);
      double old_sl = PositionGetDouble(POSITION_SL);
      double tp = PositionGetDouble(POSITION_TP);
      double new_sl = 0.0;

      if(type == POSITION_TYPE_BUY)
      {
         double profit = bid - open;
         if(profit < TSL_trigger_points * _Point) continue;

         new_sl = NormalizeDouble(
            bid - TSL_points * _Point, _Digits);

         if(old_sl > 0.0 &&
            new_sl <= old_sl + trail_step_points * _Point)
            continue;

         if(new_sl <= open) continue;
      }
      else
      {
         double profit = open - ask;
         if(profit < TSL_trigger_points * _Point) continue;

         new_sl = NormalizeDouble(
            ask + TSL_points * _Point, _Digits);

         if(old_sl > 0.0 &&
            new_sl >= old_sl - trail_step_points * _Point)
            continue;

         if(new_sl >= open) continue;
      }

      trade.SetTypeFillingBySymbol(_Symbol);

      if(!trade.PositionModify(ticket, new_sl, tp))
      {
         Print("TRAIL FAILED ticket=", ticket,
               " retcode=", trade.ResultRetcode(),
               " ", trade.ResultRetcodeDescription());
      }
   }
}

//----------------------- Main strategy -------------------------------
void EvaluateBreakouts()
{
   if(!TradingAllowed()) return;

   if(!SpreadOK())
   {
      Print("ENTRY BLOCK: spread=",
            DoubleToString(CurrentSpreadPoints(), 1),
            " points.");
      return;
   }

   if(!VolatilityOK())
   {
      Print("ENTRY BLOCK: abnormal volatility. ATR=",
            DoubleToString(ATRCurrent()/_Point, 1),
            " points.");
      return;
   }

   double high = FindSwingHigh();
   double low  = FindSwingLow();

   if(high <= 0.0 && low <= 0.0) return;

   double buy_entry = 0.0;
   double sell_entry = 0.0;

   if(high > 0.0)
      buy_entry = NormalizeDouble(
         high + order_distance_points * _Point, _Digits);

   if(low > 0.0)
      sell_entry = NormalizeDouble(
         low - order_distance_points * _Point, _Digits);

   bool buy_exists =
      (FindOurPending(ORDER_TYPE_BUY_STOP) != 0);

   bool sell_exists =
      (FindOurPending(ORDER_TYPE_SELL_STOP) != 0);

   if(buy_entry > 0.0)
   {
      bool keep = RefreshPending(
         ORDER_TYPE_BUY_STOP, buy_entry);

      if(!keep) buy_exists = false;
   }

   if(sell_entry > 0.0)
   {
      bool keep = RefreshPending(
         ORDER_TYPE_SELL_STOP, sell_entry);

      if(!keep) sell_exists = false;
   }

   int pending_count = CountOurPending();

   if(buy_entry > 0.0 &&
      !buy_exists &&
      pending_count < max_pending_orders)
   {
      if(PlaceBuyStop(buy_entry))
         pending_count++;
   }

   if(sell_entry > 0.0 &&
      !sell_exists &&
      pending_count < max_pending_orders)
   {
      PlaceSellStop(sell_entry);
   }
}

//----------------------- Trade transaction --------------------------
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD ||
      trans.deal == 0)
      return;

   if(!HistoryDealSelect(trans.deal)) return;

   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol)
      return;

   if((long)HistoryDealGetInteger(trans.deal, DEAL_MAGIC)
      != magic_number)
      return;

   long entry =
      HistoryDealGetInteger(trans.deal, DEAL_ENTRY);

   if(entry == DEAL_ENTRY_IN && enable_oco)
   {
      long deal_type =
         HistoryDealGetInteger(trans.deal, DEAL_TYPE);

      if(deal_type == DEAL_TYPE_BUY)
      {
         ulong sell =
            FindOurPending(ORDER_TYPE_SELL_STOP);

         if(sell != 0) DeletePending(sell);
      }
      else if(deal_type == DEAL_TYPE_SELL)
      {
         ulong buy =
            FindOurPending(ORDER_TYPE_BUY_STOP);

         if(buy != 0) DeletePending(buy);
      }
   }

   if(entry == DEAL_ENTRY_OUT ||
      entry == DEAL_ENTRY_OUT_BY)
   {
      double profit =
         HistoryDealGetDouble(trans.deal, DEAL_PROFIT) +
         HistoryDealGetDouble(trans.deal, DEAL_SWAP) +
         HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);

      if(profit < 0.0)
         consecutive_losses++;
      else if(profit > 0.0)
         consecutive_losses = 0;

      Print("CLOSED deal=", trans.deal,
            " P/L=", DoubleToString(profit, 2),
            " consecutive_losses=",
            consecutive_losses);

      if(max_consecutive_losses > 0 &&
         consecutive_losses >= max_consecutive_losses)
      {
         trading_killed = true;

         Print("RISK KILL: consecutive loss limit reached.");

         if(close_pending_on_kill)
            DeleteAllPendingOrders();
      }
   }
}

//----------------------- Lifecycle ----------------------------------
int OnInit()
{
   if(_Point <= 0.0) return INIT_FAILED;

   trade.SetExpertMagicNumber(magic_number);
   trade.SetDeviationInPoints(deviation_points);
   trade.SetTypeFillingBySymbol(_Symbol);

   if(enable_atr_filter)
   {
      atr_handle =
         iATR(_Symbol, atr_timeframe, atr_period);

      if(atr_handle == INVALID_HANDLE)
      {
         Print("ATR handle creation failed.");
         return INIT_FAILED;
      }
   }

   day_key = DayKey(TimeCurrent());
   day_start_equity =
      AccountInfoDouble(ACCOUNT_EQUITY);

   Print("==============================================");
   Print("Fixed5 V2 initialized on ", _Symbol);
   Print("TF=", EnumToString(timeframe),
         " bufferPts=", order_distance_points,
         " SL=", SL_points,
         " TP=", TP_points,
         " risk%=", DoubleToString(risk_percent, 2));
   Print("Spread filter=",
         enable_spread_filter ? "ON" : "OFF",
         " maxSpreadPts=", max_spread_points);
   Print("ATR filter=",
         enable_atr_filter ? "ON" : "OFF");
   Print("Latest-swing refresh=",
         refresh_to_latest_swing ? "ON" : "OFF");
   Print("OCO=", enable_oco ? "ON" : "OFF");
   Print("News filter intentionally OFF.");
   Print("==============================================");

   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(atr_handle != INVALID_HANDLE)
      IndicatorRelease(atr_handle);
}

void OnTick()
{
   UpdateDayState();
   TrailPositions();

   if(!IsWithinTradingHours())
   {
      if(close_pending_on_kill)
         DeleteAllPendingOrders();

      return;
   }

   if(!TradingAllowed()) return;
   if(!IsNewBar()) return;

   EvaluateBreakouts();
}
//+------------------------------------------------------------------+
