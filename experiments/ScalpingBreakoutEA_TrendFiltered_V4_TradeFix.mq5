//+------------------------------------------------------------------+
//| ScalpingBreakoutEA_TrendFiltered_V2.mq5                          |
//| Original Version-1 swing-breakout engine + regime/chop gate      |
//+------------------------------------------------------------------+
#property strict
#property version "3.00"
#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\OrderInfo.mqh>

CTrade trade;
CPositionInfo pos;
COrderInfo order;

input group "=== Trading Inputs ==="
input double risk_percent=1.0;
input int TP_points=250;
input int SL_points=15;
input int TSL_trigger_points=1;
input int TSL_points=7;
input ENUM_TIMEFRAMES timeframe=PERIOD_M5;
input int magic_number=12345;
input string comment_str="Scalping Robot";
input double max_lots=0.1;

input group "=== Order Control ==="
input int max_pending_orders=10;
input int swing_search_bars=10;
input double min_order_distance_points=50;

input group "=== Time Filter ==="
enum StartHourEnum { Inactive=0,_0100=1,_0200=2,_0300=3,_0400=4,_0500=5,_0600=6,_0700=7,_0800=8,_0900=9,_1000=10,_1100=11,_1200=12,_1300=13,_1400=14,_1500=15,_1600=16,_1700=17,_1800=18,_1900=19,_2000=20,_2100=21,_2200=22,_2300=23 };
input StartHourEnum start_hour=Inactive;
input StartHourEnum end_hour=Inactive;

input group "=== Order Settings ==="
input int bars_lookback=3;
input int order_distance_points=5;
input int expiration_bars=100;

input group "=== Original Filters ==="
input bool enable_news_filter=false;
input bool enable_rsi_filter=false;
input ENUM_TIMEFRAMES rsi_tf=PERIOD_H1;
input int rsi_period=14;
input double rsi_upper=80.0;
input double rsi_lower=20.0;
input bool enable_ma_filter=false;
input ENUM_TIMEFRAMES ma_tf=PERIOD_H4;
input int ma_period=200;
input double ma_threshold_percent=5.0;

input group "=== Trend / Chop Filter V2 ==="
input bool enable_trend_filter=true;
input ENUM_TIMEFRAMES trend_tf=PERIOD_M5;
input int adx_period=14;
input double min_adx=20.0;
input double min_di_gap=4.0;
input int fast_ema_period=20;
input int slow_ema_period=50;
input double min_ema_slope_atr=0.15;
input int slope_lookback_bars=3;
input int atr_period=14;
input int atr_baseline_period=50;
input double min_atr_ratio=0.90;
input int trend_confirm_bars=1;
input int max_ema_crosses=6;
input int cross_lookback_bars=20;
input double max_extension_atr=2.50;
input bool close_pendings_when_trend_lost=true;

input group "=== Real-Tick Execution Protection ==="
input bool enable_spread_guard=true;
input double max_spread_as_sl_percent=80.0; // spread must be <= this % of SL
input bool spread_aware_entry=true;
input int extra_breakout_buffer_points=1;
input bool sane_trailing=true;
input double trail_start_R=1.25; // do not trail until this fraction of initial SL is earned
input double breakeven_R=1.50;
input double trail_distance_R=0.75;

int rsi_handle=INVALID_HANDLE, ma_handle=INVALID_HANDLE;
int adx_handle=INVALID_HANDLE, fast_ema_handle=INVALID_HANDLE, slow_ema_handle=INVALID_HANDLE, atr_handle=INVALID_HANDLE;
datetime last_bar_time=0;

bool IsNewBar(){ datetime t=iTime(_Symbol,timeframe,0); if(t!=last_bar_time){last_bar_time=t; return true;} return false; }

int CountMyPendingOrders(){int c=0; for(int i=OrdersTotal()-1;i>=0;i--){if(order.SelectByIndex(i)&&order.Symbol()==_Symbol&&order.Magic()==magic_number)c++;}return c;}

bool HasPendingType(ENUM_ORDER_TYPE type){for(int i=OrdersTotal()-1;i>=0;i--){if(order.SelectByIndex(i)&&order.Symbol()==_Symbol&&order.Magic()==magic_number&&order.OrderType()==type)return true;}return false;}

void CloseAllPendingOrders(){for(int i=OrdersTotal()-1;i>=0;i--){if(order.SelectByIndex(i)&&order.Symbol()==_Symbol&&order.Magic()==magic_number)trade.OrderDelete(order.Ticket());}}

bool IsWithinTradingHours(){MqlDateTime dt;TimeToStruct(TimeCurrent(),dt);int s=(int)start_hour,e=(int)end_hour;if(s==0||e==0)return true;return (s<=dt.hour&&dt.hour<=e)||(s>e);}

bool IsSpreadAcceptable(){
 double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK), bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
 if(ask<=0||bid<=0)return false;
 double spreadPts=(ask-bid)/_Point;
 double maxPts=MathMax(1.0,SL_points*(max_spread_as_sl_percent/100.0));
 return spreadPts<=maxPts;
}

double CurrentSpreadPoints(){double a=SymbolInfoDouble(_Symbol,SYMBOL_ASK),b=SymbolInfoDouble(_Symbol,SYMBOL_BID);return (a-b)/_Point;}

bool CopyVal(int handle,int buffer,int shift,double &v){double a[1];if(CopyBuffer(handle,buffer,shift,1,a)!=1)return false;v=a[0];return true;}

int CountEMACrosses(){
 int n=MathMax(2,cross_lookback_bars); double e[]; ArraySetAsSeries(e,true);
 if(CopyBuffer(fast_ema_handle,0,1,n+2,e)<n+2)return 999;
 int crosses=0; for(int i=1;i<n;i++){if((e[i]-e[i+1])*(e[i+1]-e[i+2])<0)crosses++;}
 return crosses;
}

bool TrendOK(int &dir){
 dir=0;
 if(!enable_trend_filter)return true;
 double adx,plus,minus,fast,slow,atr;
 if(!CopyVal(adx_handle,0,1,adx)||!CopyVal(adx_handle,1,1,plus)||!CopyVal(adx_handle,2,1,minus)||!CopyVal(fast_ema_handle,0,1,fast)||!CopyVal(slow_ema_handle,0,1,slow)||!CopyVal(atr_handle,0,1,atr)) return false;
 if(atr<=0)return false;
 double oldfast; if(!CopyVal(fast_ema_handle,0,1+slope_lookback_bars,oldfast))return false;
 double slope=MathAbs(fast-oldfast)/atr;
 double av[]; ArraySetAsSeries(av,true);
 if(CopyBuffer(atr_handle,0,1,atr_baseline_period,av)<atr_baseline_period)return false;
 double base=0; for(int i=0;i<atr_baseline_period;i++)base+=av[i]; base/=atr_baseline_period;
 if(base<=0)return false;
 double atrRatio=atr/base;
 bool bull=(fast>slow && plus>minus);
 bool bear=(fast<slow && minus>plus);
 if(!bull&&!bear)return false;
 // Balanced trend gate: direction + ADX/DI strength + at least one movement confirmation.
 // This avoids the previous all-or-nothing filter that could produce zero trades.
 bool strength=(adx>=min_adx && MathAbs(plus-minus)>=min_di_gap);
 bool movement=(slope>=min_ema_slope_atr || atrRatio>=min_atr_ratio);
 if(!strength || !movement)return false;
 if(CountEMACrosses()>max_ema_crosses)return false;
 double price=(SymbolInfoDouble(_Symbol,SYMBOL_BID)+SymbolInfoDouble(_Symbol,SYMBOL_ASK))*0.5;
 if(MathAbs(price-fast)>max_extension_atr*atr)return false;
 // One closed-bar directional confirmation.
 for(int ss=1;ss<=trend_confirm_bars;ss++){
   double f,sl,p,m,a;
   if(!CopyVal(fast_ema_handle,0,ss,f)||!CopyVal(slow_ema_handle,0,ss,sl)||!CopyVal(adx_handle,1,ss,p)||!CopyVal(adx_handle,2,ss,m)||!CopyVal(adx_handle,0,ss,a))return false;
   if(a<min_adx)return false;
   if(bull && !(f>sl&&p>m))return false;
   if(bear && !(f<sl&&m>p))return false;
 }
 dir=bull?1:-1;
 Print("TREND V4: ",dir>0?"UP":"DOWN"," ADX=",DoubleToString(adx,1)," DIgap=",DoubleToString(MathAbs(plus-minus),1)," ATRratio=",DoubleToString(atrRatio,2)," slope/ATR=",DoubleToString(slope,2));
 return true;
}

bool IsTooCloseToExistingOrder(double price){for(int i=OrdersTotal()-1;i>=0;i--){if(order.SelectByIndex(i)&&order.Symbol()==_Symbol&&order.Magic()==magic_number){if(MathAbs(order.PriceOpen()-price)<min_order_distance_points*_Point)return true;}}return false;}

double FindSwingHigh(int n){int total=iBars(_Symbol,timeframe);int maxshift=MathMin(swing_search_bars,total-n-1);for(int shift=n;shift<=maxshift;shift++){int idx=iHighest(_Symbol,timeframe,MODE_HIGH,2*n+1,shift-n);if(idx==shift)return iHigh(_Symbol,timeframe,shift);}return -1;}
double FindSwingLow(int n){int total=iBars(_Symbol,timeframe);int maxshift=MathMin(swing_search_bars,total-n-1);for(int shift=n;shift<=maxshift;shift++){int idx=iLowest(_Symbol,timeframe,MODE_LOW,2*n+1,shift-n);if(idx==shift)return iLow(_Symbol,timeframe,shift);}return -1;}

double CalculateLotSize(double risk_dist){double bal=AccountInfoDouble(ACCOUNT_BALANCE),risk=bal*risk_percent/100.0,tv=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE),ts=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);if(tv<=0||ts<=0)return SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);double loss_per_lot=(risk_dist/ts)*tv;if(loss_per_lot<=0)return SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);double lots=risk/loss_per_lot;double minl=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN),maxl=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX),step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);lots=MathMin(max_lots,MathMin(maxl,MathMax(minl,MathFloor(lots/step)*step)));return NormalizeDouble(lots,2);}

bool MarginOK(ENUM_ORDER_TYPE type,double lots,double price){double req=0;if(!OrderCalcMargin(type,_Symbol,lots,price,req))return false;return req<=AccountInfoDouble(ACCOUNT_MARGIN_FREE)*0.5;}

void SendBuyOrder(double entry){double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);if(ask>=entry)return;if(enable_spread_guard&&!IsSpreadAcceptable())return;if(spread_aware_entry){double minBuf=MathMax((double)order_distance_points,CurrentSpreadPoints()+extra_breakout_buffer_points);entry=MathMax(entry,ask+minBuf*_Point);}double sl=entry-SL_points*_Point,tp=entry+TP_points*_Point,lots=CalculateLotSize(SL_points*_Point);if(!MarginOK(ORDER_TYPE_BUY_STOP,lots,entry)){Print("BUY SKIPPED: margin check failed. lots=",DoubleToString(lots,2)," free=",DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE),2));return;}datetime exp=iTime(_Symbol,timeframe,0)+expiration_bars*PeriodSeconds(timeframe);if(!trade.BuyStop(lots,entry,_Symbol,sl,tp,ORDER_TIME_SPECIFIED,exp,comment_str))Print("BUY STOP failed: ",trade.ResultRetcodeDescription());}
void SendSellOrder(double entry){double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);if(bid<=entry)return;if(enable_spread_guard&&!IsSpreadAcceptable())return;if(spread_aware_entry){double minBuf=MathMax((double)order_distance_points,CurrentSpreadPoints()+extra_breakout_buffer_points);entry=MathMin(entry,bid-minBuf*_Point);}double sl=entry+SL_points*_Point,tp=entry-TP_points*_Point,lots=CalculateLotSize(SL_points*_Point);if(!MarginOK(ORDER_TYPE_SELL_STOP,lots,entry)){Print("SELL SKIPPED: margin check failed. lots=",DoubleToString(lots,2)," free=",DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE),2));return;}datetime exp=iTime(_Symbol,timeframe,0)+expiration_bars*PeriodSeconds(timeframe);if(!trade.SellStop(lots,entry,_Symbol,sl,tp,ORDER_TIME_SPECIFIED,exp,comment_str))Print("SELL STOP failed: ",trade.ResultRetcodeDescription());}

void TrailStop(){
 double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID),ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
 for(int i=PositionsTotal()-1;i>=0;i--){
  if(!pos.SelectByIndex(i)||pos.Symbol()!=_Symbol||pos.Magic()!=magic_number)continue;
  double initialRisk=SL_points*_Point;
  double startDist=sane_trailing?MathMax(TSL_trigger_points*_Point,initialRisk*trail_start_R):TSL_trigger_points*_Point;
  double trailDist=sane_trailing?MathMax(TSL_points*_Point,initialRisk*trail_distance_R):TSL_points*_Point;
  double beDist=initialRisk*breakeven_R;
  if(pos.PositionType()==POSITION_TYPE_BUY){
   double profit=bid-pos.PriceOpen();
   if(profit>=beDist){ double n=pos.PriceOpen()+_Point; if(n>pos.StopLoss()+_Point) trade.PositionModify(pos.Ticket(),n,pos.TakeProfit()); }
   if(profit>=startDist){ double n=bid-trailDist; if(n>pos.StopLoss()+_Point) trade.PositionModify(pos.Ticket(),n,pos.TakeProfit()); }
  }else{
   double profit=pos.PriceOpen()-ask;
   if(profit>=beDist){ double n=pos.PriceOpen()-_Point; if(pos.StopLoss()==0||n<pos.StopLoss()-_Point) trade.PositionModify(pos.Ticket(),n,pos.TakeProfit()); }
   if(profit>=startDist){ double n=ask+trailDist; if(pos.StopLoss()==0||n<pos.StopLoss()-_Point) trade.PositionModify(pos.Ticket(),n,pos.TakeProfit()); }
  }
 }
}

int OnInit(){trade.SetExpertMagicNumber(magic_number);trade.SetDeviationInPoints(10);trade.SetTypeFillingBySymbol(_Symbol);if(enable_rsi_filter)rsi_handle=iRSI(_Symbol,rsi_tf,rsi_period,PRICE_CLOSE);if(enable_ma_filter)ma_handle=iMA(_Symbol,ma_tf,ma_period,0,MODE_SMA,PRICE_CLOSE);adx_handle=iADX(_Symbol,trend_tf,adx_period);fast_ema_handle=iMA(_Symbol,trend_tf,fast_ema_period,0,MODE_EMA,PRICE_CLOSE);slow_ema_handle=iMA(_Symbol,trend_tf,slow_ema_period,0,MODE_EMA,PRICE_CLOSE);atr_handle=iATR(_Symbol,trend_tf,atr_period);if(adx_handle==INVALID_HANDLE||fast_ema_handle==INVALID_HANDLE||slow_ema_handle==INVALID_HANDLE||atr_handle==INVALID_HANDLE)return INIT_FAILED;return INIT_SUCCEEDED;}
void OnDeinit(const int reason){if(rsi_handle!=INVALID_HANDLE)IndicatorRelease(rsi_handle);if(ma_handle!=INVALID_HANDLE)IndicatorRelease(ma_handle);IndicatorRelease(adx_handle);IndicatorRelease(fast_ema_handle);IndicatorRelease(slow_ema_handle);IndicatorRelease(atr_handle);}

void OnTick(){
 TrailStop();
 if(!IsWithinTradingHours()){CloseAllPendingOrders();return;}
 // Do NOT delete valid pending orders merely because spread widens for a tick.
 // Spread is checked again when a new order is actually submitted.
 if(!IsNewBar())return;
 int dir=0;
 if(!TrendOK(dir)){
   if(close_pendings_when_trend_lost)CloseAllPendingOrders();
   Print("NO ENTRY: trend gate rejected this bar. Spread=",DoubleToString(CurrentSpreadPoints(),1)," pts");
   return;
 }
 if(CountMyPendingOrders()>=max_pending_orders)return;
 if(enable_spread_guard&&!IsSpreadAcceptable()){
   Print("NO ENTRY: spread too high = ",DoubleToString(CurrentSpreadPoints(),1)," pts; limit=",DoubleToString(SL_points*(max_spread_as_sl_percent/100.0),1));
   return;
 }
 int n=bars_lookback/2+1;
 double hi=FindSwingHigh(n),lo=FindSwingLow(n);
 if(dir<0)hi=-1;
 if(dir>0)lo=-1;
 if(hi>0&&!HasPendingType(ORDER_TYPE_BUY_STOP)){
   double e=hi+order_distance_points*_Point;
   if(!IsTooCloseToExistingOrder(e))SendBuyOrder(e);
 }
 if(lo>0&&!HasPendingType(ORDER_TYPE_SELL_STOP)){
   double e=lo-order_distance_points*_Point;
   if(!IsTooCloseToExistingOrder(e))SendSellOrder(e);
 }
}
