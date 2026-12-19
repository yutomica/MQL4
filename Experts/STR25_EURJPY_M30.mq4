//+------------------------------------------------------------------+
//|                         価格チャネルブレイクEA
//+------------------------------------------------------------------+

/*
売買ロジック
- En:
  Close1>EMA120ならshift1からChannelBars本の最高Bid高値+現在spreadに買い逆指値、
  Close1<EMA120なら同最安値に売り逆指値を置く。UTC指定時間内の新バーで試行し、期限は1足。
  新規候補の価格・SL・数量は固定し、TC取得待ちは当該バー内だけ保持する。
  期限切れ確認後は2秒待つ。141の明示拒否のみ初回から30秒以内に5秒以上あけて最大2回再試行する。
- Ex:
  新バーに、約定足から直前確定足までの最高/最低終値とTrailATR×ATRでSLを有利な方向へ追尾する。
  ギャップで追尾SLを越えた時は成行決済を要求する。週末・日次期限には未約定注文も取り消す。
  HoldBars経過、金曜UTC20:00以降、またはExitMinuteUTC指定時の日次期限でも決済する。
  決済要求と追尾SL候補はチケット別に保持し、失敗後は5秒以上空けて再試行する。
- SL/TP:
  SLはATR(ATRPeriod)のStopATR倍を予約価格から離して同時発注し、固定TPは置かない。
- ポジション数・ロット:
  同一Symbol/Magicは最大1注文。新規候補はSignalTimeframeの各バーで最大1件、決済バーは再入場しない。
  残高と有効証拠金の小さい方に対するSL損失率で計算し、ロットステップ単位で切り下げる。
*/

#property strict
#property description "価格チャネル逆指値・EMA120フィルター・ATR追尾。"

#include <Original/TradeControl.mqh>
#include <Original/Mail.mqh>

#define MAGIC 2026112125
#define COMMENT "STR25"

//+------------------------------------------------------------------+
//| EAパラメータ設定情報                                             |
//+------------------------------------------------------------------+
sinput string TradeSymbol = "EURJPY";
sinput ENUM_TIMEFRAMES SignalTimeframe = PERIOD_M30;
input int ATRPeriod = 14;
input int ChannelBars = 16;
input double StopATR = 3.0;
input double TrailATR = 2.0;
sinput int EntryStartUTC = 60;
sinput int EntryEndUTC = 1200;
sinput int ExitMinuteUTC = 1200; // UTC20:00で日次決済。
input int HoldBars = 24;
sinput double EntryRiskPercent = 0.25;
sinput double MaxSpreadPips = 2.0;
sinput int Slippage = 20; // point
sinput int BrokerWinterUTCOffset = 2;
sinput int BrokerSummerUTCOffset = 3;
sinput bool UseUSDST = true;
sinput string EquityFileName = "";

//+------------------------------------------------------------------+
//| グローバル変数                                                   |
//+------------------------------------------------------------------+
string gLogIdentity = "", gExitPrefix = "", gTradeBarKey = "", gTrailPrefix = "";
datetime gLastBar = 0, gLastTick = 0;
double gLastEquity = 0, gLastBalance = 0, gPeakEquity = 0;
double gMaxDDMoney = 0, gMaxDDPercent = 0;
int gEquityFile = INVALID_HANDLE;
datetime gLastTradeBar = 0, gLastExitBar = 0, gEntryOpportunityBar = 0;
int gTrailTicket = 0, gEntryWaitTicket = 0;
double gTrailStop = 0;
bool gEntryReady = false, gStateHealthy = true;
int gExitTickets[];
uint gExitRetryTimes[];
bool gExitRetried[];
uint gTrailRetryTime=0;
bool gTrailRetried=false, gReleasePending=false, gRestorePending=true;
bool gTrailReadPending=false, gTrailSavePending=false;
int gInstanceHandle=INVALID_HANDLE;
int gEntrySide=-1;
int gEntryAttempts=0;
uint gFirstSend=0, gLastReject=0, gExpiredAt=0;
bool gExpiryWait=false, gTCWaitLogged=false, gPendingUnknown=false;
datetime gPendingExpiry=0, gLastSkipBar=0;
int gDeleteTicket=0;
uint gDeleteTime=0;
const int ENTRY_INTERVAL_MS=2000;
string gEntryPendingKey="";
bool gEntryBlocked=false;
datetime gEntryBar=0, gEntryExpiration=0;
double gEntryPrice=0, gEntryStop=0, gEntryLots=0;

//+------------------------------------------------------------------+
int OnInit()
{
   gLastBar=0;gLastTick=0;gLastTradeBar=0;gLastExitBar=0;gEntryOpportunityBar=0;gEntryWaitTicket=0;
   gTrailTicket=0;gTrailStop=0;gTrailRetryTime=0;gTrailRetried=false;gTrailReadPending=false;gTrailSavePending=false;
   gEntrySide=-1;gEntryBar=0;gEntryExpiration=0;gReleasePending=false;gRestorePending=true;gStateHealthy=true;gEntryBlocked=false;
   gEntryAttempts=0;gFirstSend=0;gLastReject=0;gExpiredAt=0;
   gExpiryWait=false;gTCWaitLogged=false;gPendingUnknown=false;gPendingExpiry=0;
   gLastSkipBar=0;gDeleteTicket=0;gDeleteTime=0;
   gMaxDDMoney=0;gMaxDDPercent=0;
   ArrayResize(gExitTickets,0);ArrayResize(gExitRetryTimes,0);ArrayResize(gExitRetried,0);
   gLogIdentity="ea="+COMMENT+" symbol="+Symbol()+
      " tf="+StringSubstr(EnumToString((ENUM_TIMEFRAMES)Period()),7)+
      " magic="+IntegerToString(MAGIC)+" chart="+IntegerToString(ChartID())+
      " session="+IntegerToString((long)TimeLocal())+"-"+IntegerToString((long)GetTickCount())+" ";
   Print(gLogIdentity,"event=INIT_BEGIN compiled=",__DATETIME__);
   bool allowedTF=(SignalTimeframe==PERIOD_M30);
   bool allowedSymbol=(TradeSymbol=="EURJPY");
   if(!allowedTF || !allowedSymbol || (!IsTesting() && Period()!=SignalTimeframe) || StringSubstr(Symbol(),0,6)!=TradeSymbol ||
      ATRPeriod<1 || ChannelBars<1 ||
      StopATR<=0 || TrailATR<=0 || !MathIsValidNumber(StopATR) || !MathIsValidNumber(TrailATR) ||
      !MathIsValidNumber(EntryRiskPercent) || !MathIsValidNumber(MaxSpreadPips) ||
      HoldBars<1 || EntryRiskPercent<=0 || EntryRiskPercent>0.5 || MaxSpreadPips<=0 || Slippage<0 ||
      EntryStartUTC<0 || EntryEndUTC>1440 || EntryStartUTC>=EntryEndUTC || ExitMinuteUTC!=1200 ||
      BrokerWinterUTCOffset < -12 || BrokerWinterUTCOffset>14 ||
      BrokerSummerUTCOffset < -12 || BrokerSummerUTCOffset>14)
      return(INIT_PARAMETERS_INCORRECT);
   if(!TC_Init(ENTRY_INTERVAL_MS)) return(INIT_FAILED);
   if(!IsTesting())
   {
      ResetLastError();
      gInstanceHandle=FileOpen("EA.instance."+MailScope(MAGIC)+".lock",FILE_READ|FILE_WRITE|FILE_BIN);
      if(gInstanceHandle==INVALID_HANDLE)
      {Print(gLogIdentity,"event=INSTANCE_LOCK_FAILED error=",GetLastError());return(INIT_FAILED);}
      if(!EventSetTimer(1)) return(INIT_FAILED);
   }
   string scope=AccountServer()+"|"+Symbol();
   uint scopeHash=2166136261;
   for(int k=0;k<StringLen(scope);k++) scopeHash=(scopeHash^(uint)StringGetCharacter(scope,k))*16777619;
   gExitPrefix=COMMENT+".X."+IntegerToString(AccountNumber())+"."+IntegerToString(MAGIC)+"."+IntegerToString((int)scopeHash)+".";
   gTrailPrefix=gExitPrefix;
   StringReplace(gTrailPrefix,".X.",".T.");
   gTradeBarKey=COMMENT+".B."+IntegerToString(AccountNumber())+"."+IntegerToString(MAGIC)+"."+IntegerToString((int)scopeHash)+"."+IntegerToString((int)SignalTimeframe);
   gEntryPendingKey=gExitPrefix+"ENTRY_PENDING";
   if(!IsTesting()) gEntryBlocked=GlobalVariableCheck(gEntryPendingKey);
   // 注文・履歴・バー予約はTickで復元し、復元障害でも出口処理を優先する。
   gEntryReady=IsTesting();
   gPeakEquity=AccountEquity();
   if(IsTesting())
   {
      string name=(StringLen(EquityFileName)>0 ? EquityFileName : COMMENT+"_equity.csv");
      gEquityFile=FileOpen(name,FILE_WRITE|FILE_CSV|FILE_ANSI,',');
      if(gEquityFile==INVALID_HANDLE) {Print(gLogIdentity,"event=EQUITY_FILE_OPEN_FAILED error=",GetLastError());return(INIT_FAILED);}
      if(FileWrite(gEquityFile,"time","equity","balance")==0)
      {Print(gLogIdentity,"event=EQUITY_FILE_WRITE_FAILED error=",GetLastError());return(INIT_FAILED);}
   }
   Print(gLogIdentity,"event=INIT_OK timezone=US_DST winter_utc_offset=",BrokerWinterUTCOffset,
         " summer_utc_offset=",BrokerSummerUTCOffset," driver_tf=",Period()," signal_tf=",SignalTimeframe);
   MailReconcile(COMMENT,MAGIC);
   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   if(gReleasePending) gReleasePending=!TC_End(true);
   if(gEquityFile!=INVALID_HANDLE)
   {
      if(gLastTick>0 && FileWrite(gEquityFile,TimeToString(gLastTick,TIME_DATE|TIME_SECONDS),
         DoubleToString(AccountEquity(),2),DoubleToString(AccountBalance(),2))==0)
         Print(gLogIdentity,"event=EQUITY_FILE_WRITE_FAILED error=",GetLastError());
      FileClose(gEquityFile);gEquityFile=INVALID_HANDLE;
   }
   if(gInstanceHandle!=INVALID_HANDLE) {FileClose(gInstanceHandle);gInstanceHandle=INVALID_HANDLE;}
   Print(gLogIdentity,"event=DEINIT reason=",reason," currency=",AccountCurrency(),
         " tick_size=",DoubleToString(SymbolInfoDouble(Symbol(),SYMBOL_TRADE_TICK_SIZE),Digits),
         " tick_value=",DoubleToString(MarketInfo(Symbol(),MODE_TICKVALUE),8)," max_dd_money=",DoubleToString(gMaxDDMoney,2),
         " max_dd_percent=",DoubleToString(gMaxDDPercent,4));
}

//+------------------------------------------------------------------+
void OnTimer()
{
   if(gReleasePending) gReleasePending=!TC_End(true);
}

void OnTick()
{
   MailReconcile(COMMENT,MAGIC);
   datetime now=TimeCurrent();
   int y=TimeYear(now-BrokerWinterUTCOffset*3600);
   datetime mar=StrToTime(IntegerToString(y)+".03.01 09:00"),nov=StrToTime(IntegerToString(y)+".11.01 09:00");
   datetime ds=mar+(7-TimeDayOfWeek(mar))%7*86400+7*86400,de=nov+(7-TimeDayOfWeek(nov))%7*86400;
   int utcOffset=BrokerWinterUTCOffset;
   if(UseUSDST && now>=ds && now<de) utcOffset=BrokerSummerUTCOffset;
   datetime nowUTC=now-utcOffset*3600;
   long utcDay=(long)nowUTC/86400;
   int utcMinute=TimeHour(nowUTC)*60+TimeMinute(nowUTC);
   bool weekendFlat=(TimeDayOfWeek(nowUTC)==5 && utcMinute>=1200) || TimeDayOfWeek(nowUTC)==6 || TimeDayOfWeek(nowUTC)==0;

   double eq=AccountEquity();
   if(gPeakEquity<=0 || eq>gPeakEquity) gPeakEquity=eq;
   double dd=gPeakEquity-eq,ddp=(gPeakEquity>0 ? dd/gPeakEquity*100.0 : 0);
   if(dd>gMaxDDMoney) gMaxDDMoney=dd;
   if(ddp>gMaxDDPercent) gMaxDDPercent=ddp;
   if(gEquityFile!=INVALID_HANDLE && gLastTick>0 && (long)now/86400!=(long)gLastTick/86400 &&
      FileWrite(gEquityFile,TimeToString(gLastTick,TIME_DATE|TIME_SECONDS),DoubleToString(gLastEquity,2),DoubleToString(gLastBalance,2))==0)
      Print(gLogIdentity,"event=EQUITY_FILE_WRITE_FAILED error=",GetLastError());
   gLastTick=now;gLastEquity=eq;gLastBalance=AccountBalance();

   if(gReleasePending) gReleasePending=!TC_End(true);
   if(gReleasePending) return; // APIを再送せず、完了保存と解放だけを再試行する。
   datetime bar=iTime(Symbol(),SignalTimeframe,0);
   if(!gEntryReady && bar>0 && bar<=now && now<bar+PeriodSeconds(SignalTimeframe)){gLastBar=bar;gEntryReady=true;}
   int requiredBars=(int)MathMax(MathMax(ChannelBars+1,120),ATRPeriod)+5;
   bool seriesReady=(iBars(Symbol(),SignalTimeframe)>=requiredBars && bar>0 && bar<=now && now<bar+PeriodSeconds(SignalTimeframe) &&
                     iTime(Symbol(),SignalTimeframe,requiredBars-1)>0 && iTime(Symbol(),SignalTimeframe,1)>0 &&
                     iTime(Symbol(),SignalTimeframe,1)+PeriodSeconds(SignalTimeframe)<=now);
   bool newBar=(seriesReady && bar!=gLastBar);
   if(newBar || (gEntrySide>=0 && (gEntryBar!=bar || now>=gEntryExpiration || weekendFlat ||
      utcMinute<EntryStartUTC || utcMinute>=EntryEndUTC || utcMinute>=ExitMinuteUTC)))
   {
      if(gEntrySide>=0) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=SIGNAL_EXPIRED bar=",gEntryBar," attempts=",gEntryAttempts);
      gEntrySide=-1;gEntryAttempts=0;gTCWaitLogged=false;gEntryOpportunityBar=0;
      if(newBar) gLastBar=bar;
   }
   int occupied=0;
   bool closedThisTick=false,pendingSeen=false;
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(i>=OrdersTotal()) {gRestorePending=true;continue;}
      if(!OrderSelect(i,SELECT_BY_POS,MODE_TRADES))
      {Print(gLogIdentity,"event=ORDER_SELECT_FAILED error=",GetLastError());gStateHealthy=false;gRestorePending=true;occupied++;continue;}
      if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=MAGIC) continue;
      occupied++;
      if(OrderType()!=OP_BUY && OrderType()!=OP_SELL && OrderType()!=OP_BUYSTOP && OrderType()!=OP_SELLSTOP) continue;
      int ticket=OrderTicket(),side=OrderType();
      int held=iBarShift(Symbol(),SignalTimeframe,OrderOpenTime(),false);
      bool isPending=(side==OP_BUYSTOP || side==OP_SELLSTOP);
      if(isPending)
      {
         gEntryWaitTicket=ticket;gPendingExpiry=OrderExpiration();pendingSeen=true;
         if(newBar && gPendingExpiry>0 && now>=gPendingExpiry) gEntryOpportunityBar=bar;
      }
      bool timeExit=false;
      if(ExitMinuteUTC>=0)
      {
         datetime opened=OrderOpenTime();
         int oy=TimeYear(opened-BrokerWinterUTCOffset*3600);
         datetime omar=StrToTime(IntegerToString(oy)+".03.01 09:00"),onov=StrToTime(IntegerToString(oy)+".11.01 09:00");
         datetime ods=omar+(7-TimeDayOfWeek(omar))%7*86400+7*86400,ode=onov+(7-TimeDayOfWeek(onov))%7*86400;
         int openOffset=BrokerWinterUTCOffset;
         if(UseUSDST && opened>=ods && opened<ode) openOffset=BrokerSummerUTCOffset;
         timeExit=(utcMinute>=ExitMinuteUTC || (long)(opened-openOffset*3600)/86400<utcDay);
      }
      bool mustExit=(weekendFlat || timeExit || (!isPending && held>=HoldBars) ||
         (isPending && OrderExpiration()>0 && now>=OrderExpiration()));
      string key=gExitPrefix+IntegerToString(ticket);
      int pending=-1;
      for(int j=0;j<ArraySize(gExitTickets);j++) if(gExitTickets[j]==ticket) pending=j;
      // 旧版の取消予約は、逆指値の間に破棄する。新しい取消は決済予約と分離する。
      bool saved=(!IsTesting() && GlobalVariableCheck(key));
      if(saved && (isPending || ticket==gEntryWaitTicket))
      {
         if(!GlobalVariableDel(key)) Print(gLogIdentity,"event=CANCEL_STATE_CLEANUP_FAILED ticket=",ticket," error=",GetLastError());
         GlobalVariablesFlush();saved=false;
      }
      if(!isPending && ticket==gEntryWaitTicket)
      {
         gEntryWaitTicket=0;gPendingExpiry=0;gEntryOpportunityBar=0;gPendingUnknown=false;
      }
      string trailKey=gTrailPrefix+IntegerToString(ticket);
      if(!isPending && !mustExit && pending<0 && !saved)
      {
         if(gTrailTicket!=ticket)
         {
            gTrailTicket=ticket;gTrailStop=0;gTrailRetryTime=0;gTrailRetried=false;gTrailReadPending=false;gTrailSavePending=false;
         }
         if(!IsTesting() && (newBar || gRestorePending || gTrailStop<=0 || gTrailReadPending))
         {
            bool hadReadFailure=gTrailReadPending;
            gTrailReadPending=false;
            if(GlobalVariableCheck(trailKey))
            {
               double savedTrail=0;
               if(!GlobalVariableGet(trailKey,savedTrail) || !MathIsValidNumber(savedTrail) || savedTrail<=0)
               {gTrailReadPending=true;gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=TRAIL_STATE_READ_FAILED ticket=",ticket);}
               else if(gTrailStop<=0 || (side==OP_BUY ? savedTrail>gTrailStop : savedTrail<gTrailStop)) gTrailStop=savedTrail;
            }
            if(hadReadFailure && !gTrailReadPending) gRestorePending=true;
         }
         double priceTick=SymbolInfoDouble(Symbol(),SYMBOL_TRADE_TICK_SIZE);
         if(priceTick<=0) priceTick=Point;
         RefreshRates();
         if(newBar && !gTrailReadPending && held>0 && held<iBars(Symbol(),SignalTimeframe))
         {
            double trailATR=iATR(Symbol(),SignalTimeframe,ATRPeriod,1);
            int extremeShift=(side==OP_BUY ? iHighest(Symbol(),SignalTimeframe,MODE_CLOSE,held,1) :
                                           iLowest(Symbol(),SignalTimeframe,MODE_CLOSE,held,1));
            double extreme=(extremeShift>=0 ? iClose(Symbol(),SignalTimeframe,extremeShift) : 0);
            if(trailATR>0 && extreme>0 && priceTick>0 && Bid>0 && Ask>=Bid)
            {
               double nextStop=extreme+(side==OP_BUY ? -TrailATR*trailATR : TrailATR*trailATR+Ask-Bid);
               nextStop=NormalizeDouble((side==OP_BUY ? MathFloor(nextStop/priceTick) : MathCeil(nextStop/priceTick))*priceTick,Digits);
               bool improves=(nextStop>0 && (OrderStopLoss()<=0 || (side==OP_BUY ? nextStop>OrderStopLoss() : nextStop<OrderStopLoss())));
               if(improves && (gTrailStop<=0 || (side==OP_BUY ? nextStop>gTrailStop : nextStop<gTrailStop)))
               {
                  gTrailStop=nextStop;
                  if(!IsTesting()) gTrailSavePending=true;
               }
            }
         }
         // 未読の保存値を上書きしない。保存失敗はメモリに残し、成功するまで復帰扱いにしない。
         if(!IsTesting() && gTrailSavePending && !gTrailReadPending && gTrailStop>0)
         {
            ResetLastError();
            if(GlobalVariableSet(trailKey,gTrailStop)==0)
            {gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=TRAIL_STATE_SAVE_FAILED ticket=",ticket," error=",GetLastError());}
            else {GlobalVariablesFlush();gTrailSavePending=false;gRestorePending=true;}
         }
         if(!gTrailReadPending && gTrailStop>0 && OrderStopLoss()>0 && (side==OP_BUY ? gTrailStop<=OrderStopLoss() : gTrailStop>=OrderStopLoss()))
         {
            gTrailStop=0;gTrailSavePending=false;
            if(!IsTesting() && GlobalVariableCheck(trailKey))
            {if(!GlobalVariableDel(trailKey)) Print(gLogIdentity,"event=TRAIL_STATE_CLEANUP_FAILED ticket=",ticket," error=",GetLastError());GlobalVariablesFlush();}
         }
         if(gTrailStop>0 && Bid>0 && Ask>=Bid && priceTick>0)
         {
            if(side==OP_BUY ? gTrailStop>=Bid : gTrailStop<=Ask) mustExit=true;
            else if(!gTrailRetried || (uint)((IsTesting() ? (uint)now : GetTickCount())-gTrailRetryTime)>=(uint)(IsTesting() ? 5 : 5000))
            {
               // 価格制約による見送りは原本同様5秒後。TC待ちだけは次tickで継続する。
               gTrailRetryTime=(IsTesting() ? (uint)now : GetTickCount());gTrailRetried=true;
               double stopGap=MarketInfo(Symbol(),MODE_STOPLEVEL)*Point;
               double freezeGap=MarketInfo(Symbol(),MODE_FREEZELEVEL)*Point;
               double gap=(side==OP_BUY ? Bid-gTrailStop : gTrailStop-Ask);
               if(gap>=stopGap+priceTick && gap>freezeGap+priceTick && !gReleasePending &&
                  (IsTesting() || (IsConnected() && IsExpertEnabled() && MQLInfoInteger(MQL_TRADE_ALLOWED))))
               {
                  if(!TC_Begin()) gTrailRetried=false;
                  else
                  {
                     RefreshRates();
                     ResetLastError();
                     bool selected=OrderSelect(ticket,SELECT_BY_TICKET);
                     int selectError=GetLastError();
                     double currentGap=(side==OP_BUY ? Bid-gTrailStop : gTrailStop-Ask);
                     double currentStopGap=MarketInfo(Symbol(),MODE_STOPLEVEL)*Point;
                     double currentFreeze=MarketInfo(Symbol(),MODE_FREEZELEVEL)*Point;
                     bool valid=(selected && OrderCloseTime()==0 && OrderSymbol()==Symbol() && OrderMagicNumber()==MAGIC &&
                        OrderType()==side && Bid>0 && Ask>=Bid && currentStopGap>=0 && currentFreeze>=0 &&
                        currentGap>=currentStopGap+priceTick && currentGap>currentFreeze+priceTick &&
                        (OrderStopLoss()<=0 || (side==OP_BUY ? gTrailStop>OrderStopLoss() : gTrailStop<OrderStopLoss())));
                     if(!valid)
                     {
                        TC_End(false);
                        if(!selected) {gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=TRAIL_SELECT_FAILED error=",selectError);}
                     }
                     else
                     {
                        ResetLastError();
                        bool modified=OrderModify(ticket,OrderOpenPrice(),gTrailStop,OrderTakeProfit(),0,clrNONE);
                        int error=GetLastError();
                        gReleasePending=!TC_End(true);
                        gTrailRetryTime=(IsTesting() ? (uint)TimeCurrent() : GetTickCount());gTrailRetried=true;
                        if(!modified) Print(gLogIdentity,"event=TRAIL_MODIFY_FAILED ticket=",ticket," error=",error," retry_after_seconds=5");
                        else
                        {
                           gTrailStop=0;gTrailSavePending=false;
                           if(!IsTesting() && !gTrailReadPending && GlobalVariableCheck(trailKey))
                           {if(!GlobalVariableDel(trailKey)) Print(gLogIdentity,"event=TRAIL_STATE_CLEANUP_FAILED ticket=",ticket," error=",GetLastError());GlobalVariablesFlush();}
                        }
                     }
                  }
               }
            }
         }
      }
      if(!mustExit && pending<0 && !saved) continue;
      if(isPending) pendingSeen=false; // 取消との競合はチケットで再照合する。
      if(!isPending && pending<0)
      {
         int size=ArraySize(gExitTickets);
         bool retryResized=(ArrayResize(gExitRetryTimes,size+1)==size+1);
         bool ticketResized=(ArrayResize(gExitTickets,size+1)==size+1);
         bool flagResized=(ArrayResize(gExitRetried,size+1)==size+1);
         if(!retryResized || !ticketResized || !flagResized)
         {ArrayResize(gExitTickets,size);ArrayResize(gExitRetryTimes,size);ArrayResize(gExitRetried,size);gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=EXIT_REQUEST_RETAIN_FAILED ticket=",ticket);continue;}
         pending=size;gExitTickets[pending]=ticket;gExitRetryTimes[pending]=0;gExitRetried[pending]=false;
      }
      if(!IsTesting() && !saved && !isPending)
      {
         ResetLastError();
         if(GlobalVariableSet(key,1.0)==0){gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=EXIT_STATE_SAVE_FAILED ticket=",ticket," error=",GetLastError());}
         else GlobalVariablesFlush();
      }
      uint retryClock=(IsTesting() ? (uint)now : GetTickCount());
      if(isPending && gDeleteTicket==ticket && (uint)(retryClock-gDeleteTime)<(uint)(IsTesting() ? 5 : 5000)) continue;
      if(!isPending && gExitRetried[pending] && (uint)(retryClock-gExitRetryTimes[pending])<(uint)(IsTesting() ? 5 : 5000)) continue;
      if(gReleasePending || !IsTradeAllowed() || (!IsTesting() && !IsConnected()) || !TC_Begin()) continue;
      ResetLastError();
      RefreshRates(); // false also means the quotes are already current.
      ResetLastError();
      if(!OrderSelect(ticket,SELECT_BY_TICKET)){int error=GetLastError();TC_End(false);gStateHealthy=false;gRestorePending=true;Print(gLogIdentity,"event=EXIT_SELECT_FAILED ticket=",ticket," error=",error);continue;}
      if(OrderCloseTime()!=0 || OrderSymbol()!=Symbol() || OrderMagicNumber()!=MAGIC || OrderType()!=side)
      {
         TC_End(false);
         if(isPending) Print(gLogIdentity,"event=PENDING_CHANGED ticket=",ticket," type=",OrderType()," close=",OrderCloseTime());
         continue;
      }
      if(isPending && !weekendFlat && !timeExit && (OrderExpiration()<=0 || TimeCurrent()<OrderExpiration()))
      {TC_End(false);continue;}
      double exitPrice=(side==OP_BUY || side==OP_SELLSTOP ? Bid : Ask);
      double freeze=MarketInfo(Symbol(),MODE_FREEZELEVEL)*Point;
      if(exitPrice<=0 || !MathIsValidNumber(exitPrice) || freeze<0) {TC_End(false);continue;}
      if(isPending)
      {
         double pendingDistance=(side==OP_BUYSTOP ? OrderOpenPrice()-Ask : Bid-OrderOpenPrice());
         if(freeze>0 && pendingDistance<=freeze) {TC_End(false);continue;}
      }
      else if(freeze>0 &&
         ((OrderStopLoss()>0 && (side==OP_BUY ? exitPrice-OrderStopLoss() : OrderStopLoss()-exitPrice)<=freeze) ||
          (OrderTakeProfit()>0 && (side==OP_BUY ? OrderTakeProfit()-exitPrice : exitPrice-OrderTakeProfit())<=freeze)))
         {TC_End(false);continue;} // 凍結制約の解消まで要求を保持する。
      ResetLastError();
      bool exitOK=(isPending ? OrderDelete(ticket,clrNONE) : OrderClose(ticket,OrderLots(),exitPrice,Slippage,clrNONE));
      int error=GetLastError();
      gReleasePending=!TC_End(true);
      retryClock=IsTesting() ? (uint)TimeCurrent() : GetTickCount();
      if(isPending)
      {
         gDeleteTicket=ticket;gDeleteTime=retryClock;
         if(exitOK) occupied--;
         else Print(gLogIdentity,"event=PENDING_DELETE_RECHECK ticket=",ticket," error=",error);
         continue;
      }
      gExitRetryTimes[pending]=retryClock;gExitRetried[pending]=true;
      if(!exitOK)
         Print(gLogIdentity,"event=EXIT_FAILED ticket=",ticket," error=",error," retry_after_seconds=5");
      else
      {
         occupied--;
         closedThisTick=true;gLastExitBar=bar;gTrailTicket=0;gTrailStop=0;gTrailReadPending=false;gTrailSavePending=false;
         if(!IsTesting() && GlobalVariableCheck(trailKey))
         {if(!GlobalVariableDel(trailKey)) Print(gLogIdentity,"event=TRAIL_STATE_CLEANUP_FAILED ticket=",ticket," error=",GetLastError());GlobalVariablesFlush();}
         int last=ArraySize(gExitTickets)-1;
         gExitTickets[pending]=gExitTickets[last];gExitRetryTimes[pending]=gExitRetryTimes[last];gExitRetried[pending]=gExitRetried[last];
         ArrayResize(gExitTickets,last);ArrayResize(gExitRetryTimes,last);ArrayResize(gExitRetried,last);
         if(!IsTesting() && GlobalVariableCheck(key))
         {if(!GlobalVariableDel(key)) Print(gLogIdentity,"event=EXIT_STATE_CLEANUP_FAILED ticket=",ticket," error=",GetLastError());GlobalVariablesFlush();}
      }
   }

   // SELECT_BY_TICKET は未決済と履歴の両方を検索する。注文一覧から消えただけでは再発注しない。
   if(gEntryWaitTicket>0 && !pendingSeen)
   {
      ResetLastError();
      if(!OrderSelect(gEntryWaitTicket,SELECT_BY_TICKET) || OrderSymbol()!=Symbol() || OrderMagicNumber()!=MAGIC)
      {
         if(!gPendingUnknown) Print(gLogIdentity,"event=PENDING_UNCONFIRMED ticket=",gEntryWaitTicket," error=",GetLastError());
         gPendingUnknown=true;
         if(newBar && gPendingExpiry>0 && now>=gPendingExpiry) gEntryOpportunityBar=bar;
      }
      else
      {
         gPendingUnknown=false;
         bool filled=(OrderType()==OP_BUY || OrderType()==OP_SELL);
         bool ended=(OrderCloseTime()>0);
         if(filled || ended)
         {
            if(filled)
            {
               gEntryOpportunityBar=0;gEntrySide=-1;
               if(OrderCloseTime()>=bar) gLastExitBar=bar;
               if(!ended && occupied==0) occupied++;
            }
            else
            {
               bool expired=(gPendingExpiry>0 && OrderCloseTime()>=gPendingExpiry);
               if(expired)
               {
                  gExpiredAt=IsTesting() ? (uint)TimeCurrent() : GetTickCount();
                  gExpiryWait=true;
                  if(OrderCloseTime()>=bar && gLastTradeBar<bar) gEntryOpportunityBar=bar;
               }
               Print(gLogIdentity,"event=PENDING_ENDED ticket=",gEntryWaitTicket," reason=",expired ? "AT_EXPIRY" : "CANCELLED",
                     " close=",OrderCloseTime()," expiration=",gPendingExpiry);
            }
            gEntryWaitTicket=0;gPendingExpiry=0;
         }
      }
   }
   if(gReleasePending) return;
   if(occupied==0)
   {
      // サーバーSL等で消滅した建玉の追尾保存待ちは、新しい注文を停止させない。
      gTrailTicket=0;gTrailStop=0;gTrailReadPending=false;gTrailSavePending=false;
   }
   if(newBar || gRestorePending)
   {
      bool recovered=(!gTrailReadPending && !gTrailSavePending);
      if(!IsTesting() && GlobalVariableCheck(gTradeBarKey))
      {
         double saved=0;
         if(!GlobalVariableGet(gTradeBarKey,saved) || !MathIsValidNumber(saved) || saved!=MathFloor(saved) || saved<0) recovered=false;
         else if((datetime)saved>gLastTradeBar) gLastTradeBar=(datetime)saved;
      }
      for(int pool=0;pool<2;pool++)
      {
         int total=(pool==0 ? OrdersTotal() : OrdersHistoryTotal());
         for(int j=0;j<total;j++)
         {
            if((pool==0 && j>=OrdersTotal()) || !OrderSelect(j,SELECT_BY_POS,pool==0 ? MODE_TRADES : MODE_HISTORY)) {recovered=false;continue;}
            if(OrderSymbol()!=Symbol() || OrderMagicNumber()!=MAGIC ||
               (OrderType()!=OP_BUY && OrderType()!=OP_SELL && OrderType()!=OP_BUYSTOP && OrderType()!=OP_SELLSTOP)) continue;
            int openedShift=iBarShift(Symbol(),SignalTimeframe,OrderOpenTime(),false);
            datetime openedBar=(openedShift>=0 ? iTime(Symbol(),SignalTimeframe,openedShift) : 0);
            if(openedBar>gLastTradeBar) gLastTradeBar=openedBar;
            if((OrderType()==OP_BUY || OrderType()==OP_SELL) && OrderCloseTime()>=bar) gLastExitBar=bar;
         }
      }
      if(recovered && !IsTesting() && gLastTradeBar>0)
      {
         if(GlobalVariableSet(gTradeBarKey,(double)gLastTradeBar)==0) recovered=false;
         else GlobalVariablesFlush();
      }
      gStateHealthy=recovered;gRestorePending=false;
      if(!recovered) {gEntrySide=-1;gEntryOpportunityBar=0;Print(gLogIdentity,"event=STATE_RESTORE_FAILED retry=next_signal_bar");}
   }
   if(newBar && !weekendFlat && utcMinute>=EntryStartUTC && utcMinute<EntryEndUTC &&
      (gEntryBlocked || occupied>0 || gEntryWaitTicket>0 || gLastExitBar>=bar || !gStateHealthy))
      Print(gLogIdentity,"event=ENTRY_SKIPPED reason=",gEntryBlocked ? "BLOCKED" : !gStateHealthy ? "STATE" :
            gEntryWaitTicket>0 ? "PENDING" : occupied>0 ? "OCCUPIED" : "EXIT_BAR"," ticket=",gEntryWaitTicket);
   if(gEntrySide>=0 && (occupied>0 || gEntryWaitTicket>0 || gLastExitBar>=bar))
   {
      Print(gLogIdentity,"event=ENTRY_SKIPPED reason=ORDER_CHANGED attempts=",gEntryAttempts);
      gEntrySide=-1;
   }
   if(gEntryBlocked || gEntryWaitTicket>0 || occupied>0 || closedThisTick || !seriesReady || !gStateHealthy || weekendFlat ||
      utcMinute<EntryStartUTC || utcMinute>=EntryEndUTC || (ExitMinuteUTC>=0 && utcMinute>=ExitMinuteUTC) || gLastExitBar>=bar) return;
   if(gEntrySide<0)
   {
      if((!newBar && gEntryOpportunityBar!=bar) || gLastTradeBar>=bar) return;
      bool logSkip=(gLastSkipBar!=bar);
      gLastSkipBar=bar;
      if(!IsTesting() && (!IsConnected() || !IsExpertEnabled() || !MQLInfoInteger(MQL_TRADE_ALLOWED)))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=TRADING_DISABLED bar=",bar);return;}
      ResetLastError();
      RefreshRates(); // false also means the quotes are already current.
      double pip=Point*(Digits==3 || Digits==5 ? 10.0 : 1.0);
      if(Bid<=0 || Ask<=Bid || Ask-Bid>MaxSpreadPips*pip+Point*1e-6)
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=SPREAD bar=",bar," bid=",Bid," ask=",Ask);return;}

      double atr=iATR(Symbol(),SignalTimeframe,ATRPeriod,1);
      if(atr<=0 || !MathIsValidNumber(atr))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=ATR bar=",bar);return;}
      double c1=iClose(Symbol(),SignalTimeframe,1);
      double ema1=iMA(Symbol(),SignalTimeframe,120,0,MODE_EMA,PRICE_CLOSE,1);
      int highShift=iHighest(Symbol(),SignalTimeframe,MODE_HIGH,ChannelBars,1);
      int lowShift=iLowest(Symbol(),SignalTimeframe,MODE_LOW,ChannelBars,1);
      if(highShift<0 || lowShift<0 || c1<=0 || ema1<=0 || !MathIsValidNumber(c1) || !MathIsValidNumber(ema1))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=INDICATOR bar=",bar);return;}
      double upper=iHigh(Symbol(),SignalTimeframe,highShift),lower=iLow(Symbol(),SignalTimeframe,lowShift);
      if(upper<=0 || lower<=0 || upper<lower || !MathIsValidNumber(upper) || !MathIsValidNumber(lower))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=CHANNEL bar=",bar);return;}
      int side=-1;
      if(c1>ema1) side=OP_BUY;
      if(c1<ema1) side=OP_SELL;
      if(side<0)
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=NO_SIGNAL bar=",bar);return;}
      double tick=SymbolInfoDouble(Symbol(),SYMBOL_TRADE_TICK_SIZE);
      if(tick<=0) tick=Point;
      double tv=MarketInfo(Symbol(),MODE_TICKVALUE),step=MarketInfo(Symbol(),MODE_LOTSTEP);
      double minLot=MarketInfo(Symbol(),MODE_MINLOT),maxLot=MarketInfo(Symbol(),MODE_MAXLOT);
      if(tick<=0 || tv<=0 || step<=0 || minLot<=0 || maxLot<minLot ||
         !MathIsValidNumber(tick) || !MathIsValidNumber(tv) || !MathIsValidNumber(step) ||
         !MathIsValidNumber(minLot) || !MathIsValidNumber(maxLot))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=LOT_SPEC bar=",bar);return;}
      double entry=(side==OP_BUY ? upper+Ask-Bid : lower);
      entry=NormalizeDouble((side==OP_BUY ? MathCeil(entry/tick) : MathFloor(entry/tick))*tick,Digits);
      double minDist=MarketInfo(Symbol(),MODE_STOPLEVEL)*Point+tick;
      if((side==OP_BUY && (Ask>=entry || entry-Ask<minDist)) ||
         (side==OP_SELL && (Bid<=entry || Bid-entry<minDist)))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=ENTRY_DISTANCE bar=",bar," bid=",Bid," ask=",Ask," entry=",entry," min_distance=",minDist);return;}
      double stop=entry+(side==OP_BUY ? -StopATR : StopATR)*atr;
      stop=NormalizeDouble((side==OP_BUY ? MathFloor(stop/tick) : MathCeil(stop/tick))*tick,Digits);
      if(stop<=0 || MathAbs(entry-stop)<minDist)
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=SL_DISTANCE bar=",bar," bid=",Bid," ask=",Ask," entry=",entry," min_distance=",minDist," stop=",stop);return;}
      datetime expiration=bar+PeriodSeconds(SignalTimeframe);
      if(expiration<=now) {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=SIGNAL_EXPIRED bar=",bar);return;}
      double capital=MathMin(AccountBalance(),AccountEquity()),risk=MathAbs(entry-stop)/tick*tv;
      if(capital<=0 || risk<=0)
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=CAPITAL bar=",bar);return;}
      double lots=MathMin(capital*EntryRiskPercent/100.0/risk,maxLot);
      lots=NormalizeDouble(MathFloor((lots+1e-10)/step)*step,8);
      if(lots<minLot || !MathIsValidNumber(lots))
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=LOT_SIZE bar=",bar);return;}
      ResetLastError();
      double freeAfter=AccountFreeMarginCheck(Symbol(),side,lots);
      int marginError=GetLastError();
      if(marginError!=0 || freeAfter<0.3*capital)
      {if(logSkip) Print(gLogIdentity,"event=ENTRY_SKIPPED reason=MARGIN bar=",bar);return;}
      gEntryOpportunityBar=0;
      gEntrySide=side;gEntryBar=bar;gEntryExpiration=expiration;
      gEntryPrice=entry;gEntryStop=stop;gEntryLots=lots;
   }
   uint clockNow=IsTesting() ? (uint)TimeCurrent() : GetTickCount();
   if(gExpiryWait)
   {
      if((uint)(clockNow-gExpiredAt)<(uint)(IsTesting() ? ENTRY_INTERVAL_MS/1000 : ENTRY_INTERVAL_MS))
      {
         if(!gTCWaitLogged) Print(gLogIdentity,"event=ENTRY_WAIT reason=EXPIRY interval_ms=",ENTRY_INTERVAL_MS," bar=",bar);
         gTCWaitLogged=true;return;
      }
      gExpiryWait=false;
   }
   if(gEntryAttempts>0)
   {
      if((uint)(clockNow-gFirstSend)>=(uint)(IsTesting() ? 30 : 30000))
      {Print(gLogIdentity,"event=ENTRY_SKIPPED reason=RETRY_TIMEOUT attempts=",gEntryAttempts);gEntrySide=-1;return;}
      if((uint)(clockNow-gLastReject)<(uint)(IsTesting() ? 5 : 5000)) return;
   }
   if(!TC_Begin())
   {
      if(!gTCWaitLogged) Print(gLogIdentity,"event=ENTRY_WAIT reason=TRADE_CONTROL bar=",bar);
      gTCWaitLogged=true;return;
   }
   gTCWaitLogged=false;
   bool invalid=false;
   for(int pool=0;pool<2;pool++)
   {
      int total=(pool==0 ? OrdersTotal() : OrdersHistoryTotal());
      for(int j=0;j<total;j++)
      {
         if((pool==0 && j>=OrdersTotal()) || !OrderSelect(j,SELECT_BY_POS,pool==0 ? MODE_TRADES : MODE_HISTORY))
         {invalid=true;gStateHealthy=false;gRestorePending=false;break;}
         if(OrderSymbol()==Symbol() && OrderMagicNumber()==MAGIC &&
            (pool==0 || OrderOpenTime()>=gEntryBar || ((OrderType()==OP_BUY || OrderType()==OP_SELL) && OrderCloseTime()>=gEntryBar))) {invalid=true;break;}
      }
      if(invalid) break;
   }
   if(invalid) {TC_End(false);gEntrySide=-1;Print(gLogIdentity,"event=ENTRY_SKIPPED reason=ORDER_RECHECK");return;}
   // 不明な送信結果でも同じバーへ再送しないよう、API前に予約を永続化する。
   gLastTradeBar=gEntryBar;gEntryOpportunityBar=0;gEntryWaitTicket=0;
   if(!IsTesting())
   {
      ResetLastError();
      if(GlobalVariableSet(gTradeBarKey,(double)gEntryBar)==0)
      {
         int error=GetLastError();TC_End(false);gEntrySide=-1;gStateHealthy=false;gRestorePending=false;
         Print(gLogIdentity,"event=TRADE_BAR_SAVE_FAILED error=",error);return;
      }
      GlobalVariablesFlush();
   }
   RefreshRates();
   datetime sendNow=TimeCurrent(),sendUTC=sendNow-utcOffset*3600;
   int sendMinute=TimeHour(sendUTC)*60+TimeMinute(sendUTC);
   double pip=Point*(Digits==3 || Digits==5 ? 10.0 : 1.0);
   double tick=SymbolInfoDouble(Symbol(),SYMBOL_TRADE_TICK_SIZE);
   if(tick<=0) tick=Point;
   double tv=MarketInfo(Symbol(),MODE_TICKVALUE),step=MarketInfo(Symbol(),MODE_LOTSTEP);
   double minLot=MarketInfo(Symbol(),MODE_MINLOT),maxLot=MarketInfo(Symbol(),MODE_MAXLOT);
   double minDist=MarketInfo(Symbol(),MODE_STOPLEVEL)*Point+tick;
   double capital=MathMin(AccountBalance(),AccountEquity()),distance=MathAbs(gEntryPrice-gEntryStop);
   invalid=(!IsTradeAllowed() || (!IsTesting() && !IsConnected()) || gEntryBar!=iTime(Symbol(),SignalTimeframe,0) ||
      sendNow>=gEntryExpiration || sendMinute<EntryStartUTC || sendMinute>=EntryEndUTC ||
      (ExitMinuteUTC>=0 && sendMinute>=ExitMinuteUTC) || TimeDayOfWeek(sendUTC)==0 || TimeDayOfWeek(sendUTC)==6 ||
      (TimeDayOfWeek(sendUTC)==5 && sendMinute>=1200) || Point<=0 || Bid<=0 || Ask<=Bid ||
      !MathIsValidNumber(Bid) || !MathIsValidNumber(Ask) || Ask-Bid>MaxSpreadPips*pip+Point*1e-6 ||
      tick<=0 || tv<=0 || step<=0 || minLot<=0 || maxLot<minLot || gEntryLots<minLot || gEntryLots>maxLot ||
      !MathIsValidNumber(tick) || !MathIsValidNumber(tv) || !MathIsValidNumber(step) ||
      !MathIsValidNumber(minLot) || !MathIsValidNumber(maxLot) || capital<=0 || !MathIsValidNumber(capital) ||
      gEntryStop<=0 || distance<minDist || minDist<tick ||
      (gEntrySide==OP_BUY ? gEntryStop>=gEntryPrice || Ask>=gEntryPrice || gEntryPrice-Ask<minDist :
                           gEntryStop<=gEntryPrice || Bid<=gEntryPrice || Bid-gEntryPrice<minDist));
   if(!invalid)
   {
      invalid=(MathAbs(gEntryLots/step-MathRound(gEntryLots/step))>1e-7 ||
         MathAbs(gEntryPrice/tick-MathRound(gEntryPrice/tick))>1e-6 ||
         MathAbs(gEntryStop/tick-MathRound(gEntryStop/tick))>1e-6 ||
         distance/tick*tv*gEntryLots>capital*EntryRiskPercent/100.0+1e-8);
      ResetLastError();
      double freeAfter=AccountFreeMarginCheck(Symbol(),gEntrySide,gEntryLots);
      int marginError=GetLastError();
      if(marginError!=0 || freeAfter<capital*0.3) invalid=true;
   }
   if(invalid)
   {
      TC_End(false);
      Print(gLogIdentity,"event=ENTRY_SKIPPED reason=",Ask-Bid>MaxSpreadPips*pip+Point*1e-6 ? "SPREAD" :
            distance<minDist ? "SL_DISTANCE" : (gEntrySide==OP_BUY ? gEntryPrice-Ask : Bid-gEntryPrice)<minDist ?
            "ENTRY_DISTANCE" : "SEND_RECHECK"," bid=",Bid," ask=",Ask," entry=",gEntryPrice," stop=",gEntryStop," attempts=",gEntryAttempts);
      gEntrySide=-1;return;
   }
   int orderType=(gEntrySide==OP_BUY ? OP_BUYSTOP : OP_SELLSTOP);
   if(!IsTesting())
   {
      ResetLastError();
      if(GlobalVariableSet(gEntryPendingKey,(double)TimeCurrent())==0)
      {
         int stateError=GetLastError();TC_End(false);gEntrySide=-1;gEntryBlocked=true;
         Print(gLogIdentity,"event=ENTRY_PENDING_SAVE_FAILED error=",stateError);return;
      }
      GlobalVariablesFlush();
   }
   clockNow=IsTesting() ? (uint)TimeCurrent() : GetTickCount();
   if(TimeCurrent()>=gEntryExpiration || (gEntryAttempts>0 && (uint)(clockNow-gFirstSend)>=(uint)(IsTesting() ? 30 : 30000)))
   {
      TC_End(false);gEntrySide=-1;
      if(!IsTesting()) {if(!GlobalVariableDel(gEntryPendingKey)) gEntryBlocked=true;GlobalVariablesFlush();}
      Print(gLogIdentity,"event=ENTRY_SKIPPED reason=SEND_DEADLINE");return;
   }
   if(gEntryAttempts==0) gFirstSend=clockNow;
   gEntryAttempts++;
   ResetLastError();
   int newTicket=OrderSend(Symbol(),orderType,gEntryLots,gEntryPrice,Slippage,gEntryStop,0,COMMENT,MAGIC,gEntryExpiration,clrNONE);
   int error=GetLastError();
   gReleasePending=!TC_End(true);
   gEntryBlocked=(newTicket<=0 && (error==0 || error==1 || error==2 || error==6 || error==128));
   if(!IsTesting() && !gEntryBlocked)
   {
      if(!GlobalVariableDel(gEntryPendingKey)) gEntryBlocked=true;
      GlobalVariablesFlush();
   }
   if(gEntryBlocked) Print(gLogIdentity,"event=ENTRY_BLOCKED manual_reconciliation_required=1");
   if(newTicket<=0 && error==141 && !gEntryBlocked && gEntryAttempts<3 && TimeCurrent()<gEntryExpiration)
   {
      gLastReject=IsTesting() ? (uint)TimeCurrent() : GetTickCount();
      Print(gLogIdentity,"event=ENTRY_RETRY_WAIT error=141 attempts=",gEntryAttempts," retry_after_seconds=5 bar=",gEntryBar);
      return;
   }
   gEntrySide=-1;
   if(newTicket<=0) {Print(gLogIdentity,"event=ENTRY_FAILED error=",error," attempts=",gEntryAttempts," retry=none");return;}
   gEntryWaitTicket=newTicket;gPendingExpiry=gEntryExpiration;
   Print(gLogIdentity,"event=ENTRY_OK ticket=",newTicket," attempts=",gEntryAttempts," side=",orderType==OP_BUYSTOP ? "BUYSTOP" : "SELLSTOP"," lots=",DoubleToString(gEntryLots,8));
}
