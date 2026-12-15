export type Check = {
  status: 'pass' | 'fail' | 'softfail' | 'neutral' | 'none' | 'temperror' | 'permerror' | 'policy';
  domain?: string;
};
export type Delivery = { recipient?: string; spf?: Check; dkim?: Check; dmarc?: Check };
