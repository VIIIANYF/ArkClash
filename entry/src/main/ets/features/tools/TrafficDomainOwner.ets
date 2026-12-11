export interface TrafficDomainOwner {
  service?: string;
  cdn?: string;
}

// 只收录服务自用域名及公开的共享 CDN 后缀。匹配完整标签，避免把相似名称标成已知服务。
const SERVICES: Map<string, string> = new Map<string, string>([
  ['apple.com', 'Apple'],
  ['icloud.com', 'iCloud'],
  ['bilibili.com', 'bilibili'],
  ['douyin.com', 'Douyin'],
  ['github.com', 'GitHub'],
  ['githubassets.com', 'GitHub'],
  ['google.com', 'Google'],
  ['gstatic.com', 'Google'],
  ['huawei.com', 'Huawei'],
  ['microsoft.com', 'Microsoft'],
  ['microsoftonline.com', 'Microsoft'],
  ['netflix.com', 'Netflix'],
  ['nflxvideo.net', 'Netflix'],
  ['taobao.com', 'Taobao'],
  ['telegram.org', 'Telegram'],
  ['weibo.com', 'Weibo'],
  ['youtube.com', 'YouTube'],
  ['googlevideo.com', 'YouTube'],
  ['ytimg.com', 'YouTube']
]);

const CDNS: Map<string, string> = new Map<string, string>([
  ['akamaized.net', 'Akamai'],
  ['akamai.net', 'Akamai'],
  ['edgekey.net', 'Akamai'],
  ['edgesuite.net', 'Akamai'],
  ['alikunlun.com', 'Alibaba Cloud'],
  ['kunlunaq.com', 'Alibaba Cloud'],
  ['azureedge.net', 'Microsoft Azure'],
  ['azurefd.net', 'Microsoft Azure'],
  ['cloudfront.net', 'Amazon CloudFront'],
  ['fastly.net', 'Fastly'],
  ['fastlylb.net', 'Fastly'],
  ['tdnsvod1.cn', 'Tencent Cloud']
]);

export function trafficDomainOwner(domain: string): TrafficDomainOwner {
  const labels = domain.toLowerCase().replace(/\.$/, '').split('.');
  for (let index = 0; index < labels.length - 1; index++) {
    const suffix = labels.slice(index).join('.');
    const cdn = CDNS.get(suffix);
    if (cdn !== undefined) {
      return { cdn: cdn };
    }
    const service = SERVICES.get(suffix);
    if (service !== undefined) {
      return { service: service };
    }
  }
  return {};
}
