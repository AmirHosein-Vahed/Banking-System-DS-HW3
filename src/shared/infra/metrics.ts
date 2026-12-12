import type { FastifyInstance } from 'fastify';

type Labels = Readonly<Record<string, string>>;

function escapeLabelValue(value: string): string {
  return value.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n');
}

function formatLabels(labels: Labels): string {
  const entries = Object.entries(labels).sort(([a], [b]) => a.localeCompare(b));
  if (entries.length === 0) {
    return '';
  }
  const inner = entries.map(([key, value]) => `${key}="${escapeLabelValue(value)}"`).join(',');
  return `{${inner}}`;
}

function labelKey(labels: Labels): string {
  return formatLabels(labels);
}

interface HistogramEntry {
  readonly labels: Labels;
  readonly counts: number[];
  sum: number;
  count: number;
}

/**
 * Lightweight, zero-dependency Prometheus text-format (0.0.4) metrics registry.
 * Supports counters, gauges, and latency histograms for observability in Kubernetes.
 */
export class MetricsRegistry {
  private readonly help = new Map<string, string>();
  private readonly types = new Map<string, 'counter' | 'gauge' | 'histogram'>();
  private readonly counters = new Map<string, Map<string, { labels: Labels; value: number }>>();
  private readonly gauges = new Map<string, Map<string, { labels: Labels; value: number }>>();
  private readonly histograms = new Map<
    string,
    { buckets: readonly number[]; entries: Map<string, HistogramEntry> }
  >();

  registerCounter(name: string, help: string): void {
    this.help.set(name, help);
    this.types.set(name, 'counter');
    if (!this.counters.has(name)) {
      this.counters.set(name, new Map());
    }
  }

  registerGauge(name: string, help: string): void {
    this.help.set(name, help);
    this.types.set(name, 'gauge');
    if (!this.gauges.has(name)) {
      this.gauges.set(name, new Map());
    }
  }

  registerHistogram(name: string, help: string, buckets: readonly number[]): void {
    this.help.set(name, help);
    this.types.set(name, 'histogram');
    if (!this.histograms.has(name)) {
      this.histograms.set(name, {
        buckets: [...buckets].sort((a, b) => a - b),
        entries: new Map(),
      });
    }
  }

  incCounter(name: string, labels: Labels = {}, delta = 1): void {
    let map = this.counters.get(name);
    if (map === undefined) {
      map = new Map();
      this.counters.set(name, map);
    }
    const key = labelKey(labels);
    const existing = map.get(key);
    if (existing === undefined) {
      map.set(key, { labels, value: delta });
    } else {
      existing.value += delta;
    }
  }

  setGauge(name: string, value: number, labels: Labels = {}): void {
    let map = this.gauges.get(name);
    if (map === undefined) {
      map = new Map();
      this.gauges.set(name, map);
    }
    const key = labelKey(labels);
    map.set(key, { labels, value });
  }

  incGauge(name: string, labels: Labels = {}, delta = 1): void {
    let map = this.gauges.get(name);
    if (map === undefined) {
      map = new Map();
      this.gauges.set(name, map);
    }
    const key = labelKey(labels);
    const existing = map.get(key);
    if (existing === undefined) {
      map.set(key, { labels, value: delta });
    } else {
      existing.value += delta;
    }
  }

  observeHistogram(name: string, value: number, labels: Labels = {}): void {
    const histogram = this.histograms.get(name);
    if (histogram === undefined) {
      return;
    }
    const key = labelKey(labels);
    let entry = histogram.entries.get(key);
    if (entry === undefined) {
      entry = {
        labels,
        counts: histogram.buckets.map(() => 0),
        sum: 0,
        count: 0,
      };
      histogram.entries.set(key, entry);
    }
    for (let i = 0; i < histogram.buckets.length; i += 1) {
      if (value <= histogram.buckets[i]!) {
        entry.counts[i] = (entry.counts[i] ?? 0) + 1;
      }
    }
    entry.sum += value;
    entry.count += 1;
  }

  render(): string {
    const lines: string[] = [];
    for (const [name, type] of this.types.entries()) {
      const description = this.help.get(name);
      if (description !== undefined) {
        lines.push(`# HELP ${name} ${description}`);
      }
      lines.push(`# TYPE ${name} ${type}`);

      if (type === 'counter') {
        const entries = this.counters.get(name);
        if (entries !== undefined) {
          for (const entry of entries.values()) {
            lines.push(`${name}${formatLabels(entry.labels)} ${entry.value}`);
          }
        }
      } else if (type === 'gauge') {
        const entries = this.gauges.get(name);
        if (entries !== undefined) {
          for (const entry of entries.values()) {
            lines.push(`${name}${formatLabels(entry.labels)} ${entry.value}`);
          }
        }
      } else if (type === 'histogram') {
        const histogram = this.histograms.get(name);
        if (histogram !== undefined) {
          for (const entry of histogram.entries.values()) {
            for (let i = 0; i < histogram.buckets.length; i += 1) {
              const bucketLabels = { ...entry.labels, le: String(histogram.buckets[i]!) };
              lines.push(`${name}_bucket${formatLabels(bucketLabels)} ${entry.counts[i] ?? 0}`);
            }
            const infLabels = { ...entry.labels, le: '+Inf' };
            lines.push(`${name}_bucket${formatLabels(infLabels)} ${entry.count}`);
            lines.push(`${name}_sum${formatLabels(entry.labels)} ${entry.sum}`);
            lines.push(`${name}_count${formatLabels(entry.labels)} ${entry.count}`);
          }
        }
      }
    }
    return `${lines.join('\n')}\n`;
  }
}

const DEFAULT_LATENCY_BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5];

export interface HttpMetricsOptions {
  readonly service: string;
  readonly version: string;
  readonly replica?: string;
  readonly shard?: string;
}

export function createServiceMetrics(options: HttpMetricsOptions): MetricsRegistry {
  const registry = new MetricsRegistry();
  registry.registerGauge('banking_service_info', 'Static service build and identity labels');
  registry.registerCounter('http_requests_total', 'Total HTTP requests served');
  registry.registerHistogram(
    'http_request_duration_seconds',
    'HTTP request duration in seconds',
    DEFAULT_LATENCY_BUCKETS,
  );
  registry.registerGauge('http_requests_in_flight', 'Current number of in-flight HTTP requests');

  const infoLabels: Record<string, string> = {
    service: options.service,
    version: options.version,
  };
  if (options.replica !== undefined) {
    infoLabels.replica = options.replica;
  }
  if (options.shard !== undefined) {
    infoLabels.shard = options.shard;
  }
  registry.setGauge('banking_service_info', 1, infoLabels);
  registry.setGauge('http_requests_in_flight', 0, { service: options.service });
  return registry;
}

function normalizeRoute(rawUrl: string, routeUrl: string | undefined): string {
  if (typeof routeUrl === 'string' && routeUrl.length > 0) {
    return routeUrl;
  }
  const pathOnly = rawUrl.split('?')[0] ?? rawUrl;
  return pathOnly.replace(/\/A[0-9]{4}/g, '/:accountId');
}

export function attachHttpMetrics(
  app: FastifyInstance,
  registry: MetricsRegistry,
  service: string,
  version: string,
  beforeRender?: () => Promise<void> | void,
): void {
  app.addHook('onRequest', async (request, reply) => {
    reply.header('x-app-version', version);
    if (request.url === '/metrics') {
      return;
    }
    registry.incGauge('http_requests_in_flight', { service }, 1);
  });

  app.addHook('onResponse', async (request, reply) => {
    if (request.url === '/metrics') {
      return;
    }
    registry.incGauge('http_requests_in_flight', { service }, -1);
    const route = normalizeRoute(request.url, request.routeOptions?.url);
    const durationSec = Math.max(0, (Date.now() - request.startedAt) / 1000);
    registry.incCounter('http_requests_total', {
      service,
      method: request.method,
      route,
      status: String(reply.statusCode),
    });
    registry.observeHistogram('http_request_duration_seconds', durationSec, {
      service,
      method: request.method,
      route,
    });
  });

  app.get('/metrics', async (_request, reply) => {
    if (beforeRender !== undefined) {
      await beforeRender();
    }
    return reply.type('text/plain; version=0.0.4; charset=utf-8').send(registry.render());
  });
}
