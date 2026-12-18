use std::{
    cmp::Ordering,
    collections::{BTreeMap, HashMap},
    sync::Arc,
};

use crate::wire::{
    AppUsage, BREAKDOWN_VERSION, BreakdownQuery, BreakdownResponse, DayBreakdown, Document, Hour,
    HourBreakdown, NamedUsage, UsageFrame,
};

pub(crate) const RETAIN_HOURS: i64 = 31 * 24;
pub(crate) const HOUR_OUTBOUNDS: usize = 12;
pub(crate) const HOUR_DOMAINS: usize = 16;
const MAX_APPS: usize = 8;
const LEGACY_OUTBOUNDS: usize = 16;
const LEGACY_DOMAINS: usize = 24;

#[derive(Clone, Copy, Default)]
pub(crate) struct Traffic {
    pub upload: i64,
    pub download: i64,
}

impl Traffic {
    pub fn new(upload: i64, download: i64) -> Self {
        Self {
            upload: upload.max(0),
            download: download.max(0),
        }
    }

    fn total(self) -> u64 {
        self.upload as u64 + self.download as u64
    }

    pub fn empty(self) -> bool {
        self.upload == 0 && self.download == 0
    }

    pub fn add(&mut self, other: Self) {
        self.upload = self.upload.saturating_add(other.upload);
        self.download = self.download.saturating_add(other.download);
    }

    fn scaled(self, weight: f64) -> Self {
        if weight == 1.0 {
            self
        } else {
            Self {
                upload: (self.upload as f64 * weight) as i64,
                download: (self.download as f64 * weight) as i64,
            }
        }
    }
}

type Amounts = HashMap<String, Traffic>;
type Totals<'a> = HashMap<&'a str, Traffic>;

fn compare(a: &(&str, Traffic), b: &(&str, Traffic)) -> Ordering {
    b.1.total().cmp(&a.1.total()).then_with(|| a.0.cmp(b.0))
}

fn top<K: AsRef<str>>(values: &HashMap<K, Traffic>, limit: usize) -> Vec<(&str, Traffic)> {
    let mut items: Vec<_> = values
        .iter()
        .filter(|(_, traffic)| !traffic.empty())
        .map(|(name, traffic)| (name.as_ref(), *traffic))
        .collect();
    if items.len() > limit {
        items.select_nth_unstable_by(limit, compare);
        items.truncate(limit);
    }
    items.sort_unstable_by(compare);
    items
}

fn named<K: AsRef<str>>(values: &HashMap<K, Traffic>, limit: usize) -> Vec<NamedUsage> {
    top(values, limit)
        .into_iter()
        .map(|(name, traffic)| NamedUsage {
            name: name.to_owned(),
            upload: traffic.upload,
            download: traffic.download,
            apps: Vec::new(),
        })
        .collect()
}

fn apps<K: AsRef<str>>(values: &HashMap<K, Traffic>) -> Vec<AppUsage> {
    top(values, MAX_APPS)
        .into_iter()
        .map(|(bundle, traffic)| AppUsage {
            bundle: bundle.to_owned(),
            upload: traffic.upload,
            download: traffic.download,
        })
        .collect()
}

fn add(values: &mut Amounts, name: &str, traffic: Traffic, max: usize, keep: usize) {
    if traffic.empty() {
        return;
    }
    if let Some(existing) = values.get_mut(name) {
        existing.add(traffic);
        return;
    }
    values.insert(name.to_owned(), traffic);
    if values.len() > max {
        let ranked = top(values, keep);
        if let Some(&(name, bytes)) = ranked.last() {
            let threshold = name.to_owned();
            values.retain(|key, v| !compare(&(key, *v), &(&threshold, bytes)).is_gt());
        }
    }
}

fn merge<'a>(totals: &mut Totals<'a>, values: &'a Amounts, weight: f64) {
    for (name, traffic) in values {
        let delta = traffic.scaled(weight);
        if !delta.empty() {
            totals.entry(name).or_default().add(delta);
        }
    }
}

#[derive(Clone, Default)]
pub(crate) struct Bucket {
    outbounds: Amounts,
    domains: Amounts,
    apps: HashMap<String, Amounts>,
}

impl Bucket {
    fn outbound(&mut self, name: &str, traffic: Traffic) {
        add(&mut self.outbounds, name, traffic, 48, HOUR_OUTBOUNDS * 2);
    }

    fn domain(&mut self, name: &str, traffic: Traffic) {
        let previous = self.domains.len();
        add(&mut self.domains, name, traffic, 96, HOUR_DOMAINS * 2);
        if self.domains.len() < previous {
            self.apps.retain(|key, _| self.domains.contains_key(key));
        }
    }

    pub fn record(&mut self, outbound: &str, domain: &str, traffic: Traffic) {
        self.outbound(outbound, traffic);
        if !domain.is_empty() {
            self.domain(domain, traffic);
        }
    }

    pub fn reserve_domain(&mut self, domain: &str) -> bool {
        if self.apps.contains_key(domain) {
            return true;
        }
        let Some(&bytes) = self.domains.get(domain) else {
            return false;
        };
        if self.apps.len() == HOUR_DOMAINS {
            let weakest = self
                .apps
                .keys()
                .map(|name| (name.as_str(), self.domains[name]))
                .max_by(compare)
                .unwrap();
            if compare(&(domain, bytes), &weakest).is_gt() {
                return false;
            }
            let remove = weakest.0.to_owned();
            self.apps.remove(&remove);
        }
        self.apps.insert(domain.to_owned(), Amounts::new());
        true
    }

    pub fn app(&mut self, domain: &str, bundle: &str, traffic: Traffic) -> bool {
        let Some(group) = self.apps.get_mut(domain) else {
            return false;
        };
        add(group, bundle, traffic, MAX_APPS * 2, MAX_APPS);
        true
    }

    fn restore(&mut self, outbounds: &[NamedUsage], domains: &[NamedUsage], hourly: bool) {
        for item in outbounds.iter().filter(|item| valid(item)) {
            self.outbound(&item.name, Traffic::new(item.upload, item.download));
        }
        for item in domains.iter().filter(|item| valid(item)) {
            self.domain(&item.name, Traffic::new(item.upload, item.download));
            if hourly && !item.apps.is_empty() && self.reserve_domain(&item.name) {
                for app in &item.apps {
                    if !app.bundle.is_empty()
                        && app.bundle.len() <= 256
                        && app.upload >= 0
                        && app.download >= 0
                    {
                        self.app(
                            &item.name,
                            &app.bundle,
                            Traffic::new(app.upload, app.download),
                        );
                    }
                }
            }
        }
    }
}

fn valid(item: &NamedUsage) -> bool {
    !item.name.is_empty() && item.upload >= 0 && item.download >= 0
}

// 旧观察者曾重复结算关闭和内部传输。以小时总量（非每个方向）为上限，分别收敛两份排行。
fn clamp(items: &mut [NamedUsage], cap: u128) -> bool {
    let sum: u128 = items
        .iter()
        .map(|v| u128::from(Traffic::new(v.upload, v.download).total()))
        .sum();
    if sum <= cap {
        return false;
    }
    let ratio = cap as f64 / sum as f64;
    for item in items {
        if item.upload > 0 {
            item.upload = (item.upload as f64 * ratio) as i64;
        }
        if item.download > 0 {
            item.download = (item.download as f64 * ratio) as i64;
        }
    }
    true
}

// 查询与写盘只在锁内复制桶引用。排序、拼装明细、JSON 编码和文件操作均不占连接回调的锁。
#[derive(Clone, Default)]
pub(crate) struct History {
    hours: Vec<Hour>,
    pub hourly: BTreeMap<i64, Arc<Bucket>>,
    legacy: BTreeMap<i64, Arc<Bucket>>,
    pub rev: u64,
    hour_rev: u64,
}

impl History {
    pub fn restore(mut doc: Document, now: i64) -> (Self, bool) {
        if doc.version != 1 {
            return (Self::default(), false);
        }
        let retained = |hour: i64| hour > 0 && hour > now - RETAIN_HOURS && hour <= now;
        doc.hours
            .retain(|h| retained(h.hour) && h.upload >= 0 && h.download >= 0);
        doc.hours.sort_by_key(|h| h.hour);
        doc.hours.dedup_by_key(|h| h.hour);
        let mut result = Self {
            hours: doc.hours,
            ..Self::default()
        };
        let mut changed = false;
        let sanitize = doc.breakdown_version < BREAKDOWN_VERSION;
        for mut row in doc.hour_breakdowns {
            if !retained(row.hour) {
                continue;
            }
            if sanitize && let Ok(i) = result.hours.binary_search_by_key(&row.hour, |h| h.hour) {
                let h = result.hours[i];
                let cap = u128::from(Traffic::new(h.upload, h.download).total());
                changed |= clamp(&mut row.outbounds, cap);
                changed |= clamp(&mut row.domains, cap);
            }
            Arc::make_mut(result.hourly.entry(row.hour).or_default()).restore(
                &row.outbounds,
                &row.domains,
                true,
            );
        }
        for mut row in doc.days {
            if row.day <= 0 || row.day <= now / 24 - 31 || row.day > now / 24 {
                continue;
            }
            if sanitize {
                let mut all = None;
                let mut uncovered = None;
                for h in result.hours.iter().filter(|h| h.hour / 24 == row.day) {
                    let total = u128::from(Traffic::new(h.upload, h.download).total());
                    *all.get_or_insert(0) += total;
                    if !result.hourly.contains_key(&h.hour) {
                        *uncovered.get_or_insert(0) += total;
                    }
                }
                if let Some(cap) = uncovered.or(all) {
                    changed |= clamp(&mut row.outbounds, cap);
                    changed |= clamp(&mut row.domains, cap);
                }
            }
            Arc::make_mut(result.legacy.entry(row.day).or_default()).restore(
                &row.outbounds,
                &row.domains,
                false,
            );
        }
        result.rev = u64::from(!result.hourly.is_empty() || !result.legacy.is_empty());
        (result, changed)
    }

    /// 即使没有流量也保留当前空桶，订阅者才能在本地零点换天。空桶本身不触发写盘。
    pub fn sample(&mut self, hour: i64, delta: Traffic) -> bool {
        let mut changed = !delta.empty();
        let index = match self.hours.binary_search_by_key(&hour, |h| h.hour) {
            Ok(i) => i,
            Err(i) => {
                self.hours.insert(
                    i,
                    Hour {
                        hour,
                        ..Hour::default()
                    },
                );
                self.hour_rev += 1;
                i
            }
        };
        if !delta.empty() {
            let h = &mut self.hours[index];
            h.upload = h.upload.saturating_add(delta.upload);
            h.download = h.download.saturating_add(delta.download);
            self.hour_rev += 1;
        }
        let expired = self
            .hours
            .partition_point(|h| h.hour <= hour - RETAIN_HOURS)
            .max(self.hours.len().saturating_sub(RETAIN_HOURS as usize));
        if expired > 0 {
            self.hours.drain(..expired);
            self.hour_rev += 1;
        }
        let before = self.hourly.len() + self.legacy.len();
        prune(&mut self.hourly, hour, RETAIN_HOURS);
        prune(&mut self.legacy, hour / 24, 31);
        if before != self.hourly.len() + self.legacy.len() {
            self.rev += 1;
            changed = true;
        }
        changed
    }

    pub fn stamp(&self) -> (u64, u64) {
        (self.hour_rev, self.rev)
    }

    pub fn frame(&self) -> UsageFrame {
        UsageFrame {
            r#type: "usage",
            version: 1,
            hours: self.hours.clone(),
            breakdown_rev: self.rev,
        }
    }

    pub fn document(self) -> Document {
        let mut hour_breakdowns = Vec::with_capacity(self.hourly.len());
        for (hour, bucket) in self.hourly {
            let outbounds = named(&bucket.outbounds, HOUR_OUTBOUNDS);
            let mut domains = named(&bucket.domains, HOUR_DOMAINS);
            for item in &mut domains {
                if let Some(group) = bucket.apps.get(&item.name) {
                    item.apps = apps(group);
                }
            }
            if !outbounds.is_empty() || !domains.is_empty() {
                hour_breakdowns.push(HourBreakdown {
                    hour,
                    outbounds,
                    domains,
                });
            }
        }
        let mut days = Vec::with_capacity(self.legacy.len());
        for (day, bucket) in self.legacy {
            let outbounds = named(&bucket.outbounds, LEGACY_OUTBOUNDS);
            let domains = named(&bucket.domains, LEGACY_DOMAINS);
            if !outbounds.is_empty() || !domains.is_empty() {
                days.push(DayBreakdown {
                    day,
                    outbounds,
                    domains,
                });
            }
        }
        Document {
            version: 1,
            breakdown_version: BREAKDOWN_VERSION,
            hours: self.hours,
            hour_breakdowns,
            days,
        }
    }

    pub fn query(&self, query: BreakdownQuery) -> BreakdownResponse {
        let range = query.start_hour..query.end_hour;
        let mut outbounds = Totals::new();
        let mut domains = Totals::new();
        for (_, bucket) in self.hourly.range(range.clone()) {
            merge(&mut outbounds, &bucket.outbounds, 1.0);
            merge(&mut domains, &bucket.domains, 1.0);
        }
        for (&day, bucket) in &self.legacy {
            let start = day * 24;
            if range.is_empty() || start + 24 <= range.start || start >= range.end {
                continue;
            }
            // 升级当日旧明细和新增小时互不重叠；跨本地零点仅折算未覆盖小时的流量份额。
            let mut weight = 1.0;
            if start < range.start || start + 24 > range.end {
                let mut uncovered = 0_u128;
                let mut overlap = 0_u128;
                for h in &self.hours {
                    if h.hour / 24 != day || self.hourly.contains_key(&h.hour) {
                        continue;
                    }
                    let total = u128::from(Traffic::new(h.upload, h.download).total());
                    uncovered += total;
                    if range.contains(&h.hour) {
                        overlap += total;
                    }
                }
                if uncovered > 0 {
                    if overlap == 0 {
                        continue;
                    }
                    weight = overlap as f64 / uncovered as f64;
                }
            }
            merge(&mut outbounds, &bucket.outbounds, weight);
            merge(&mut domains, &bucket.domains, weight);
        }
        let mut domains = named(&domains, query.domain_limit);
        if !domains.is_empty() {
            let indices: HashMap<_, _> = domains
                .iter()
                .enumerate()
                .map(|(index, item)| (item.name.as_str(), index))
                .collect();
            let mut totals = vec![Totals::new(); domains.len()];
            for (_, bucket) in self.hourly.range(range) {
                for (domain, group) in &bucket.apps {
                    if let Some(&index) = indices.get(domain.as_str()) {
                        merge(&mut totals[index], group, 1.0);
                    }
                }
            }
            for (item, values) in domains.iter_mut().zip(totals) {
                item.apps = apps(&values);
            }
        }
        BreakdownResponse {
            start_hour: query.start_hour,
            end_hour: query.end_hour,
            breakdown_rev: self.rev,
            outbounds: named(&outbounds, query.outbound_limit),
            domains,
        }
    }
}

fn prune(map: &mut BTreeMap<i64, Arc<Bucket>>, now: i64, limit: i64) {
    while map
        .first_key_value()
        .is_some_and(|(&k, _)| k <= now - limit)
        || map.len() > limit as usize
    {
        map.pop_first();
    }
}
