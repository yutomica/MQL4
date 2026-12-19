#ifndef ORIGINAL_TRADE_RETRY_MQH
#define ORIGINAL_TRADE_RETRY_MQH

// 新規注文の同一候補（OCOでは片脚）ごとに保持する。注文API・予約・永続化はEAの責務。
const uint TR_WAIT_MS=5000;
const uint TR_LIMIT_MS=30000;
const int  TR_MAX_ATTEMPTS=3;

uint TR_Now()
{
   return IsTesting() ? (uint)((long)TimeCurrent()*1000) : GetTickCount();
}

// 失敗したAPIのエラーに対してだけ使う。結果不明時は注文・履歴の照合を優先する。
bool TR_Uncertain(const int error)
{
   return error==0 || error==1 || error==2 || error==6 || error==128;
}

struct TradeRetry
{
   int attempts;
   uint firstSend,lastReject;
   void Reset()
   {
      attempts=0; firstSend=0; lastReject=0;
   }
   bool Expired()
   {
      return attempts>=TR_MAX_ATTEMPTS || (attempts>0 && (uint)(TR_Now()-firstSend)>=TR_LIMIT_MS);
   }
   // 141で継続を許可された候補用。各EAの足・取引時間・価格等は別途確認する。
   bool Ready()
   {
      return attempts==0 || (!Expired() && (uint)(TR_Now()-lastReject)>=TR_WAIT_MS);
   }
   // 実行権取得や待機を数えず、実際のOrderSend直前だけ呼ぶ。
   void Sent()
   {
      if(attempts==0) firstSend=TR_Now();
      attempts++;
   }
   bool Retry141(const int ticket,const int error)
   {
      if(ticket>0 || error!=141 || attempts==0 || Expired()) return false;
      lastReject=TR_Now();
      return true;
   }
};
#endif
