//+------------------------------------------------------------------+
//| NoShenanigans_ScalpingEA.mq5                                    |
//| Clean-room MT5 implementation inspired by publicly described     |
//| No Shenanigans / Mr CapFree Scalping Robot features.             |
//|                                                                  |
//| IMPORTANT: This is NOT the vendor's proprietary source code.     |
//| The public material documents filters, trailing profiles,       |
//| money-management modes and asset profiles, but not every        |
//| proprietary entry detail. This EA uses a transparent M1         |
//| momentum-breakout entry so it can be tested and audited.         |
//+------------------------------------------------------------------+
#property strict
#property version   "1.00"
#property description "M1 scalping EA with breakout entry, optional RSI/MA filters, spread control, risk sizing and 4 trailing modes."

#include <Trade/Trade.mqh>
CTrade trade;

enum ENUM_LOT_MODE
  {
   LOT_FIXED=0,
   LOT_RISK_BALANCE=1,
   LOT_RISK_EQUITY=2,
   LOT_RISK_FREEMARGIN=3
  };

enum ENUM_TRAIL_MODE
  {
   TRAIL_AGGRESSIVE=0,
   TRAIL_LAST_CANDLES=1,
   TRAIL_FAST_MA=2,
   TRAIL_ICHIMOKU_TENKAN=3
  };

//---- Core
input ENUM_TIMEFRAMES InpTimeframe       = PERIOD_M1;
input int             InpBreakoutBars    = 5;
input int             InpEntryBufferPts  = 5;
input bool            InpOneTradeAtTime  = true;
input long            InpMagic           = 26092901;
input string          InpComment         = "NS Scalper";

//---- Lot sizing
input ENUM_LOT_MODE   InpLotMode         = LOT_FIXED;
input double          InpFixedLots       = 0.01;
input double          InpRiskPercent     = 0.50;

//---- Stops / targets
input bool            InpUseATRStops     = true;
input int             InpATRPeriod       = 14;
input double          InpSL_ATR           = 1.20;
input double          InpTP_ATR           = 1.50;
input int             InpFixedSLPoints   = 250;
input int             InpFixedTPPoints   = 300;

//---- Spread / execution
input bool            InpUseSpreadFilter = true;
input double          InpMaxSpreadPoints = 80;
input int              InpDeviationPts   = 20;

//---- Filters (off by default so the entry engine is not over-filtered)
input bool            InpUseRSIFilter    = false;
input int             InpRSIPeriod       = 14;
input double          InpRSIMinLong      = 50.0;
input double          InpRSIMaxLong      = 70.0;
input double          InpRSIMinShort     = 30.0;
input double          InpRSIMaxShort     = 50.0;

input bool            InpUseMAFilter     = true;
input int              InpMAPeriod       = 20;
input ENUM_MA_METHOD  InpMAMethod        = MODE_EMA;
input int              InpMAExtremePts   = 0;

//---- Session / days
input bool            InpUseSession      = true;
input int             InpStartHour      = 7;
input int             InpStartMinute    = 0;
input int             InpEndHour        = 20;
input int             InpEndMinute      = 0;
input bool            InpTradeMonday    = true;
input bool            InpTradeTuesday   = true;
input bool            InpTradeWednesday = true;
input bool            InpTradeThursday  = true;
input bool            InpTradeFriday    = true;

//---- Account protection
input bool            InpUseDailyLimits  = true;
input double          InpDailyLossPct    = 3.0;
input double          InpDailyProfitPct  = 0.0;
input int             InpMaxPositions    = 1;

//---- Trailing
input bool             InpUseTrailing    = true;
input ENUM_TRAIL_MODE  InpTrailMode      = TRAIL_AGGRESSIVE;
input int               InpTrailStartPts  = 100;
input int               InpTrailDistancePts= 70;
input int               InpTrailStepPts   = 10;
input int               InpTrailCandles  = 2;
input int               InpTrailMAPeriod = 9;
input int               InpTrailTenkan   = 9;

int hATR=-1,hRSI=-1,hMA=-1,hTrailMA=-1,hIchi=-1;
datetime g_lastBar=0;
datetime g_dayStart=0;
double g_dayStartBalance=0.0;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviationPts);
   trade.SetTypeFillingBySymbol(_Symbol);

   if(InpUseATRStops)
      hATR=iATR(_Symbol,InpTimeframe,InpATRPeriod);
   if(InpUseRSIFilter)
      hRSI=iRSI(_Symbol,InpTimeframe,InpRSIPeriod,PRICE_CLOSE);
   if(InpUseMAFilter)
      hMA=iMA(_Symbol,InpTimeframe,InpMAPeriod,0,InpMAMethod,PRICE_CLOSE);
   if(InpTrailMode==TRAIL_FAST_MA)
      hTrailMA=iMA(_Symbol,InpTimeframe,InpTrailMAPeriod,0,MODE_EMA,PRICE_CLOSE);
   if(InpTrailMode==TRAIL_ICHIMOKU_TENKAN)
      hIchi=iIchimoku(_Symbol,InpTimeframe,InpTrailTenkan,26,52);

   if((InpUseATRStops && hATR<0) || (InpUseRSIFilter && hRSI<0) ||
      (InpUseMAFilter && hMA<0) || (InpTrailMode==TRAIL_FAST_MA && hTrailMA<0) ||
      (InpTrailMode==TRAIL_ICHIMOKU_TENKAN && hIchi<0))
      return INIT_FAILED;

   ResetDailyStats(true);
   Print("NS Scalper initialized on ",_Symbol," TF=",EnumToString(InpTimeframe));
   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR>=0) IndicatorRelease(hATR);
   if(hRSI>=0) IndicatorRelease(hRSI);
   if(hMA>=0) IndicatorRelease(hMA);
   if(hTrailMA>=0) IndicatorRelease(hTrailMA);
   if(hIchi>=0) IndicatorRelease(hIchi);
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   ResetDailyStats(false);
   ManageTrailing();

   if(!IsNewBar()) return;
   if(!TradingAllowed()) return;
   if(InpUseSpreadFilter && CurrentSpreadPoints()>InpMaxSpreadPoints) return;
   if(CountMyPositions()>=InpMaxPositions) return;
   if(InpOneTradeAtTime && CountMyPositions()>0) return;

   MqlRates r[];
   ArraySetAsSeries(r,true);
   int need=MathMax(InpBreakoutBars+3,10);
   if(CopyRates(_Symbol,InpTimeframe,0,need,r)<need) return;

   // Use the just-closed candle for the signal and the range before it.
   double rangeHigh=r[2].high;
   double rangeLow =r[2].low;
   for(int i=3;i<InpBreakoutBars+2;i++)
     {
      rangeHigh=MathMax(rangeHigh,r[i].high);
      rangeLow =MathMin(rangeLow,r[i].low);
     }

   double close1=r[1].close;
   double buffer=InpEntryBufferPts*_Point;
   bool longSignal=(close1>rangeHigh+buffer);
   bool shortSignal=(close1<rangeLow-buffer);

   if(longSignal && LongFilters(close1)) OpenPosition(ORDER_TYPE_BUY);
   else if(shortSignal && ShortFilters(close1)) OpenPosition(ORDER_TYPE_SELL);
  }

//+------------------------------------------------------------------+
bool IsNewBar()
  {
   datetime t=iTime(_Symbol,InpTimeframe,0);
   if(t==0 || t==g_lastBar) return false;
   g_lastBar=t;
   return true;
  }

//+------------------------------------------------------------------+
bool LongFilters(double price)
  {
   if(InpUseMAFilter)
     {
      double ma=BufferValue(hMA,0,1);
      if(ma==EMPTY_VALUE) return false;
      if(price<=ma) return false;
      if(InpMAExtremePts>0 && (price-ma)/_Point>InpMAExtremePts) return false;
     }
   if(InpUseRSIFilter)
     {
      double rsi=BufferValue(hRSI,0,1);
      if(rsi<InpRSIMinLong || rsi>InpRSIMaxLong) return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
bool ShortFilters(double price)
  {
   if(InpUseMAFilter)
     {
      double ma=BufferValue(hMA,0,1);
      if(ma==EMPTY_VALUE) return false;
      if(price>=ma) return false;
      if(InpMAExtremePts>0 && (ma-price)/_Point>InpMAExtremePts) return false;
     }
   if(InpUseRSIFilter)
     {
      double rsi=BufferValue(hRSI,0,1);
      if(rsi<InpRSIMinShort || rsi>InpRSIMaxShort) return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
void OpenPosition(ENUM_ORDER_TYPE type)
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol,tick)) return;

   double entry=(type==ORDER_TYPE_BUY ? tick.ask : tick.bid);
   double slDist,tpDist;
   if(InpUseATRStops)
     {
      double atr=BufferValue(hATR,0,1);
      if(atr<=0 || atr==EMPTY_VALUE) return;
      slDist=atr*InpSL_ATR;
      tpDist=atr*InpTP_ATR;
     }
   else
     {
      slDist=InpFixedSLPoints*_Point;
      tpDist=InpFixedTPPoints*_Point;
     }

   double minStop=MinStopDistance();
   slDist=MathMax(slDist,minStop);
   tpDist=MathMax(tpDist,minStop);

   double sl=(type==ORDER_TYPE_BUY ? entry-slDist : entry+slDist);
   double tp=(type==ORDER_TYPE_BUY ? entry+tpDist : entry-tpDist);
   sl=NormalizeDouble(sl,_Digits);
   tp=NormalizeDouble(tp,_Digits);

   double lots=CalculateLots(slDist);
   if(lots<=0) return;

   bool ok=false;
   if(type==ORDER_TYPE_BUY) ok=trade.Buy(lots,_Symbol,0.0,sl,tp,InpComment);
   else                    ok=trade.Sell(lots,_Symbol,0.0,sl,tp,InpComment);

   if(!ok || !TradeRetcodeOK())
      Print("ENTRY FAIL ",EnumToString(type)," retcode=",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
   else
      Print("ENTRY ",EnumToString(type)," lots=",DoubleToString(lots,2)," SL=",DoubleToString(sl,_Digits)," TP=",DoubleToString(tp,_Digits));
  }

//+------------------------------------------------------------------+
double CalculateLots(double slDistance)
  {
   if(InpLotMode==LOT_FIXED) return NormalizeVolume(InpFixedLots);

   double base=AccountInfoDouble(ACCOUNT_BALANCE);
   if(InpLotMode==LOT_RISK_EQUITY) base=AccountInfoDouble(ACCOUNT_EQUITY);
   if(InpLotMode==LOT_RISK_FREEMARGIN) base=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double riskMoney=base*InpRiskPercent/100.0;
   if(riskMoney<=0 || slDistance<=0) return 0;

   double tickSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   double tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickValue<=0) tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   if(tickSize<=0 || tickValue<=0) return 0;

   double lossPerLot=(slDistance/tickSize)*tickValue;
   if(lossPerLot<=0) return 0;
   return NormalizeVolume(riskMoney/lossPerLot);
  }

//+------------------------------------------------------------------+
double NormalizeVolume(double lots)
  {
   double minLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double maxLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(step<=0) step=minLot;
   lots=MathMax(minLot,MathMin(maxLot,lots));
   lots=MathFloor(lots/step+1e-9)*step;
   return NormalizeDouble(lots,2);
  }

//+------------------------------------------------------------------+
double MinStopDistance()
  {
   long stops=(long)SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   return MathMax((double)stops*_Point,2.0*_Point);
  }

//+------------------------------------------------------------------+
bool TradeRetcodeOK()
  {
   uint rc=trade.ResultRetcode();
   return (rc==TRADE_RETCODE_DONE || rc==TRADE_RETCODE_DONE_PARTIAL || rc==TRADE_RETCODE_PLACED);
  }

//+------------------------------------------------------------------+
void ManageTrailing()
  {
   if(!InpUseTrailing) return;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;

      ENUM_POSITION_TYPE pt=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double open=PositionGetDouble(POSITION_PRICE_OPEN);
      double oldSL=PositionGetDouble(POSITION_SL);
      double tp=PositionGetDouble(POSITION_TP);
      MqlTick tick; if(!SymbolInfoTick(_Symbol,tick)) continue;
      double price=(pt==POSITION_TYPE_BUY?tick.bid:tick.ask);
      double profitPts=(pt==POSITION_TYPE_BUY?(price-open):(open-price))/_Point;
      if(profitPts<InpTrailStartPts) continue;

      double newSL=oldSL;
      if(InpTrailMode==TRAIL_AGGRESSIVE)
         newSL=(pt==POSITION_TYPE_BUY?price-InpTrailDistancePts*_Point:price+InpTrailDistancePts*_Point);
      else if(InpTrailMode==TRAIL_LAST_CANDLES)
         newSL=TrailFromCandles(pt);
      else if(InpTrailMode==TRAIL_FAST_MA)
         newSL=BufferValue(hTrailMA,0,1);
      else if(InpTrailMode==TRAIL_ICHIMOKU_TENKAN)
         newSL=BufferValue(hIchi,0,1);

      if(newSL<=0 || newSL==EMPTY_VALUE) continue;
      newSL=NormalizeDouble(newSL,_Digits);
      double minDist=MinStopDistance();
      if(pt==POSITION_TYPE_BUY) newSL=MathMin(newSL,tick.bid-minDist);
      else                      newSL=MathMax(newSL,tick.ask+minDist);
      newSL=NormalizeDouble(newSL,_Digits);

      bool improve=(pt==POSITION_TYPE_BUY ? (oldSL==0 || newSL>oldSL+InpTrailStepPts*_Point)
                                           : (oldSL==0 || newSL<oldSL-InpTrailStepPts*_Point));
      if(improve) trade.PositionModify(ticket,newSL,tp);
     }
  }

//+------------------------------------------------------------------+
double TrailFromCandles(ENUM_POSITION_TYPE pt)
  {
   MqlRates r[]; ArraySetAsSeries(r,true);
   int n=MathMax(1,InpTrailCandles);
   if(CopyRates(_Symbol,InpTimeframe,1,n,r)<n) return 0;
   double v=(pt==POSITION_TYPE_BUY?r[0].low:r[0].high);
   for(int i=1;i<n;i++) v=(pt==POSITION_TYPE_BUY?MathMin(v,r[i].low):MathMax(v,r[i].high));
   return v;
  }

//+------------------------------------------------------------------+
double BufferValue(int handle,int buffer,int shift)
  {
   if(handle<0) return EMPTY_VALUE;
   double a[]; ArraySetAsSeries(a,true);
   if(CopyBuffer(handle,buffer,shift,1,a)!=1) return EMPTY_VALUE;
   return a[0];
  }

//+------------------------------------------------------------------+
double CurrentSpreadPoints()
  {
   MqlTick t; if(!SymbolInfoTick(_Symbol,t)) return DBL_MAX;
   return (t.ask-t.bid)/_Point;
  }

//+------------------------------------------------------------------+
int CountMyPositions()
  {
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong ticket=PositionGetTicket(i); if(ticket==0) continue;
      if(PositionGetString(POSITION_SYMBOL)==_Symbol && (long)PositionGetInteger(POSITION_MAGIC)==InpMagic) n++;
     }
   return n;
  }

//+------------------------------------------------------------------+
bool TradingAllowed()
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   bool dayOK=false;
   if(dt.day_of_week==1) dayOK=InpTradeMonday;
   if(dt.day_of_week==2) dayOK=InpTradeTuesday;
   if(dt.day_of_week==3) dayOK=InpTradeWednesday;
   if(dt.day_of_week==4) dayOK=InpTradeThursday;
   if(dt.day_of_week==5) dayOK=InpTradeFriday;
   if(!dayOK) return false;

   if(InpUseSession)
     {
      int now=dt.hour*60+dt.min;
      int a=InpStartHour*60+InpStartMinute;
      int b=InpEndHour*60+InpEndMinute;
      bool inside=(a<=b ? now>=a && now<=b : now>=a || now<=b);
      if(!inside) return false;
     }

   if(InpUseDailyLimits)
     {
      double bal=AccountInfoDouble(ACCOUNT_EQUITY);
      double dd=(g_dayStartBalance>0 ? (g_dayStartBalance-bal)/g_dayStartBalance*100.0 : 0);
      double profit=(g_dayStartBalance>0 ? (bal-g_dayStartBalance)/g_dayStartBalance*100.0 : 0);
      if(InpDailyLossPct>0 && dd>=InpDailyLossPct) return false;
      if(InpDailyProfitPct>0 && profit>=InpDailyProfitPct) return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
void ResetDailyStats(bool force)
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   datetime ds=StructToTime(dt)-dt.hour*3600-dt.min*60-dt.sec;
   if(force || ds!=g_dayStart)
     {
      g_dayStart=ds;
      g_dayStartBalance=AccountInfoDouble(ACCOUNT_BALANCE);
     }
  }
//+------------------------------------------------------------------+
