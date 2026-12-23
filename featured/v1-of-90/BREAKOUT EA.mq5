//+------------------------------------------------------------------+
//| GoldBreakoutEA_Fixed.mq5                                         |
//| Corrected version of GoldBreakoutEA — fixes London range bug,   |
//| London order timing bug, adds min-lot/margin safety checks.     |
//| Uses wide (135 pip) TP/SL via pending stop orders — NOT a       |
//| scalper — designed to be much less sensitive to slippage than   |
//| the M5 scalping EA this was compared against.                  |
//+------------------------------------------------------------------+
#property copyright "Corrected version"
#property version   "2.00"
#property description "Gold breakout EA: previous day + London session high/low, wide stops, slippage-conscious"

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\OrderInfo.mqh>

CTrade trade;
CPositionInfo position;
COrderInfo order;

//--- Inputs
input group "=== Risk Management ==="
input double RiskPercent      = 1.0;   // Risk per trade (% of balance)
input double FixedLot         = 0.01;  // Fixed lot if RiskPercent=0
input int    StopLossPips     = 135;   // Initial SL in pips
input int    TakeProfitPips   = 135;   // Initial TP in pips
input bool   AllowMinLotOverride = false; // If calculated lot < broker min, trade anyway at min lot (risks more than intended)

input group "=== Trailing Stop ==="
input bool   UseTrailing      = true;
input int    TrailStartPips   = 40;    // Widened from 10 — 10 pips is smaller than typical spread+slippage on gold, causing premature/whipsawed trailing
input int    TrailStepPips    = 30;    // Widened from 10, same reasoning
input int    BreakevenPips    = 15;    // Widened from 5 — 5 pips can be eaten by spread alone, defeating the purpose of "breakeven"

input group "=== Sessions ==="
input int    LondonStartHour  = 3;     // Broker time
input bool   UseLondonSession = true;

input group "=== Execution / Slippage ==="
input int    MaxSlippagePoints = 50;   // Deviation allowed on fill — widened from original's 10, since 10 points (~1 pip)
                                        // is unrealistically tight for gold and would cause frequent rejected fills
                                        // during normal volatility, not just news spikes
input double MinMarginBufferPct = 50.0; // Require this much free margin buffer before placing an order

input group "=== Misc ==="
input int    MagicNumber = 12345;
input string TradeComment = "GoldBreakoutFixed";

//--- Globals
double PrevDayHigh, PrevDayLow;
double LondonHigh, LondonLow;
datetime LastDay = 0;
bool DailyOrdersPlaced = false;
bool LondonOrdersPlaced = false;
bool LondonScanned = false;
bool LondonStarted = false;
datetime LondonStartTime;

double PipValue() {
   return SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 10;
}

int OnInit() {
   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(MaxSlippagePoints);
   Print("GoldBreakoutEA_Fixed initialized on ", _Symbol,
         " | SL/TP=", StopLossPips, "pips | MaxSlippage=", MaxSlippagePoints, "pts");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason) {
   ObjectsDeleteAll(0, "Breakout_");
}

void OnTick() {
   datetime currentDay = iTime(_Symbol, PERIOD_D1, 0);
   if (currentDay != LastDay) {
      LastDay = currentDay;
      DailyOrdersPlaced = false;
      LondonOrdersPlaced = false;
      LondonScanned = false;
      LondonStarted = false;
      LondonStartTime = 0;
      LondonHigh = -DBL_MAX;   // FIX: no longer seeded from previous day's range —
      LondonLow  = DBL_MAX;    // starts "empty" so the actual London range gets captured correctly
      DeletePendingOrders();
      Print("New day: ", TimeToString(currentDay));
   }

   PrevDayHigh = iHigh(_Symbol, PERIOD_D1, 1);
   PrevDayLow  = iLow(_Symbol, PERIOD_D1, 1);

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);

   // --- London session tracking (FIXED) ---
   if (UseLondonSession && !LondonScanned) {
      if (dt.hour == LondonStartHour && !LondonStarted) {
         LondonStartTime = TimeCurrent();
         LondonStarted = true;
         Print("London session tracking started at ", TimeToString(LondonStartTime));
      }

      if (LondonStarted && TimeCurrent() - LondonStartTime < 3600) {
         double currentHigh = iHigh(_Symbol, PERIOD_M1, 0);
         double currentLow  = iLow(_Symbol, PERIOD_M1, 0);
         if (currentHigh > 0) LondonHigh = MathMax(LondonHigh, currentHigh);
         if (currentLow  > 0) LondonLow  = MathMin(LondonLow, currentLow);
      } else if (LondonStarted && TimeCurrent() - LondonStartTime >= 3600) {
         if (LondonHigh > -DBL_MAX && LondonLow < DBL_MAX) {
            LondonScanned = true;
            Print("London range captured: High=", LondonHigh, " Low=", LondonLow);
         } else {
            Print("London scan failed: no valid ticks captured this hour");
            LondonScanned = true; // don't retry forever if data was missing
         }
      }
   }

   // --- Place daily breakout orders once per day, early ---
   if (!DailyOrdersPlaced) {
      PlaceDailyOrders();
      DailyOrdersPlaced = true;
   }

   // --- FIX: place London orders separately, whenever the London range actually
   // finishes forming — not gated behind the daily order flag anymore ---
   if (UseLondonSession && LondonScanned && !LondonOrdersPlaced) {
      PlaceLondonOrders();
      LondonOrdersPlaced = true;
   }

   if (UseTrailing) ManageTrailing();
}

//+------------------------------------------------------------------+
//| Lot sizing — now with a min-lot safety check (FIX)               |
//| Returns -1 if RiskPercent's ideal size is below broker minimum   |
//| and AllowMinLotOverride is false, meaning: skip this trade       |
//| rather than silently risking more than intended.                 |
//+------------------------------------------------------------------+
double CalculateLotSize() {
   if (RiskPercent <= 0) return FixedLot;

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskAmount = balance * (RiskPercent / 100.0);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double slInPoints = StopLossPips * (PipValue() / point);
   double slInMoney = slInPoints * tickValue;
   double rawLot = riskAmount / slInMoney;

   double volMin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double volStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if (rawLot < volMin && !AllowMinLotOverride) {
      double riskPerLotUnit = riskAmount / MathMax(rawLot, 0.0001);
      double minLotRisk = volMin * riskPerLotUnit;
      Print("SKIPPED trade: ideal lot ", DoubleToString(rawLot,3),
            " is below broker minimum ", DoubleToString(volMin,2),
            ". Trading at minimum would risk ~$", DoubleToString(minLotRisk,2),
            " instead of the intended $", DoubleToString(riskAmount,2), ".",
            " Set AllowMinLotOverride=true to trade anyway.");
      return -1;
   }

   double lot = NormalizeDouble(MathRound(rawLot / volStep) * volStep, 2);
   lot = MathMax(lot, volMin);
   return lot;
}

//+------------------------------------------------------------------+
//| Margin check before placing any order (NEW)                      |
//+------------------------------------------------------------------+
bool HasSufficientMargin(ENUM_ORDER_TYPE orderType, double lot, double price) {
   double marginReq = 0;
   if (!OrderCalcMargin(orderType, _Symbol, lot, price, marginReq)) {
      Print("Margin calc failed");
      return false;
   }
   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if (marginReq > freeMargin * (MinMarginBufferPct / 100.0)) {
      Print("SKIPPED: margin required $", DoubleToString(marginReq,2),
            " exceeds allowed buffer of free margin $", DoubleToString(freeMargin,2));
      return false;
   }
   return true;
}

void PlaceDailyOrders() {
   double lot = CalculateLotSize();
   if (lot <= 0) return; // min-lot check failed, trade skipped

   double slPips = StopLossPips * PipValue();
   double tpPips = TakeProfitPips * PipValue();
   double bufferPips = PipValue() * 5;
   double currentBid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double currentAsk = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   double buyStopPrice  = NormalizeDouble(PrevDayHigh, _Digits);
   double sellStopPrice = NormalizeDouble(PrevDayLow, _Digits);
   double buySL  = NormalizeDouble(buyStopPrice - slPips, _Digits);
   double sellSL = NormalizeDouble(sellStopPrice + slPips, _Digits);
   double buyTP  = NormalizeDouble(buyStopPrice + tpPips, _Digits);
   double sellTP = NormalizeDouble(sellStopPrice - tpPips, _Digits);

   if (buyStopPrice > currentBid + bufferPips) {
      if (HasSufficientMargin(ORDER_TYPE_BUY_STOP, lot, buyStopPrice)) {
         if (trade.BuyStop(lot, buyStopPrice, _Symbol, buySL, buyTP, ORDER_TIME_DAY, 0, TradeComment)) {
            Print("Buy Stop (prev-day high) placed at ", buyStopPrice);
         } else {
            Print("Buy Stop failed: ", trade.ResultRetcodeDescription());
         }
      }
   } else {
      Print("Buy Stop skipped: level already broken");
   }

   if (sellStopPrice < currentAsk - bufferPips) {
      if (HasSufficientMargin(ORDER_TYPE_SELL_STOP, lot, sellStopPrice)) {
         if (trade.SellStop(lot, sellStopPrice, _Symbol, sellSL, sellTP, ORDER_TIME_DAY, 0, TradeComment)) {
            Print("Sell Stop (prev-day low) placed at ", sellStopPrice);
         } else {
            Print("Sell Stop failed: ", trade.ResultRetcodeDescription());
         }
      }
   } else {
      Print("Sell Stop skipped: level already broken");
   }
}

void PlaceLondonOrders() {
   double lot = CalculateLotSize();
   if (lot <= 0) return;
   lot = lot * 0.5; // half size for the secondary London-level orders, same as original intent

   double slPips = StopLossPips * PipValue();
   double tpPips = TakeProfitPips * PipValue();
   double bufferPips = PipValue() * 5;
   double currentBid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double currentAsk = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   double londonBuyStop  = NormalizeDouble(LondonHigh + PipValue(), _Digits);
   double londonSellStop = NormalizeDouble(LondonLow - PipValue(), _Digits);
   double londonBuySL  = NormalizeDouble(londonBuyStop - slPips, _Digits);
   double londonSellSL = NormalizeDouble(londonSellStop + slPips, _Digits);
   double londonBuyTP  = NormalizeDouble(londonBuyStop + tpPips, _Digits);
   double londonSellTP = NormalizeDouble(londonSellStop - tpPips, _Digits);

   if (londonBuyStop > currentBid + bufferPips) {
      if (HasSufficientMargin(ORDER_TYPE_BUY_STOP, lot, londonBuyStop)) {
         if (trade.BuyStop(lot, londonBuyStop, _Symbol, londonBuySL, londonBuyTP, ORDER_TIME_DAY, 0, TradeComment + "_London")) {
            Print("London Buy Stop placed at ", londonBuyStop);
         } else {
            Print("London Buy Stop failed: ", trade.ResultRetcodeDescription());
         }
      }
   } else {
      Print("London Buy Stop skipped: already broken");
   }

   if (londonSellStop < currentAsk - bufferPips) {
      if (HasSufficientMargin(ORDER_TYPE_SELL_STOP, lot, londonSellStop)) {
         if (trade.SellStop(lot, londonSellStop, _Symbol, londonSellSL, londonSellTP, ORDER_TIME_DAY, 0, TradeComment + "_London")) {
            Print("London Sell Stop placed at ", londonSellStop);
         } else {
            Print("London Sell Stop failed: ", trade.ResultRetcodeDescription());
         }
      }
   } else {
      Print("London Sell Stop skipped: already broken");
   }
}

void ManageTrailing() {
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   long minStopLevelPoints = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minStopDistance = minStopLevelPoints * point;
   if (minStopDistance == 0) minStopDistance = PipValue() * 2;

   for (int i = PositionsTotal() - 1; i >= 0; i--) {
      if (position.SelectByIndex(i) && position.Symbol() == _Symbol && position.Magic() == MagicNumber) {
         double posOpen = position.PriceOpen();
         double posSL = position.StopLoss();
         ENUM_POSITION_TYPE posType = position.PositionType();
         double currentBid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
         double currentAsk = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
         double currentPrice = (posType == POSITION_TYPE_BUY) ? currentBid : currentAsk;
         double trailDistance = TrailStepPips * PipValue();
         double profitPips = (posType == POSITION_TYPE_BUY ? currentPrice - posOpen : posOpen - currentPrice) / PipValue();
         double newSL = 0.0;
         bool shouldModify = false;
         string modType = "";

         if (profitPips >= TrailStartPips) {
            if (posType == POSITION_TYPE_BUY) {
               newSL = posOpen + BreakevenPips * PipValue();
               if (newSL > posSL + PipValue()) { shouldModify = true; modType = "Breakeven Buy"; }
            } else {
               newSL = posOpen - BreakevenPips * PipValue();
               if (newSL < posSL - PipValue() || posSL == 0) { shouldModify = true; modType = "Breakeven Sell"; }
            }
         }

         if (profitPips >= TrailStartPips + TrailStepPips) {
            if (posType == POSITION_TYPE_BUY) {
               newSL = currentPrice - trailDistance;
               if (newSL > posSL + PipValue()) { shouldModify = true; modType = "Trailing Buy"; }
            } else {
               newSL = currentPrice + trailDistance;
               if (newSL < posSL - PipValue() || posSL == 0) { shouldModify = true; modType = "Trailing Sell"; }
            }
         }

         if (shouldModify) {
            bool valid = (posType == POSITION_TYPE_BUY)
                         ? (newSL <= currentBid - minStopDistance)
                         : (newSL >= currentAsk + minStopDistance);
            if (valid) {
               if (trade.PositionModify(position.Ticket(), newSL, position.TakeProfit())) {
                  Print(modType, " SL moved to ", newSL);
               } else {
                  Print("Failed ", modType, ": ", trade.ResultRetcodeDescription());
               }
            } else {
               Print(modType, " skipped: invalid stop distance");
            }
         }
      }
   }
}

void DeletePendingOrders() {
   for (int i = OrdersTotal() - 1; i >= 0; i--) {
      if (order.SelectByIndex(i) && order.Symbol() == _Symbol && order.Magic() == MagicNumber) {
         trade.OrderDelete(order.Ticket());
      }
   }
   ObjectsDeleteAll(0, "Breakout_");
}
