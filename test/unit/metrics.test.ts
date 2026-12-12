import { describe, expect, it } from 'vitest';
import { MetricsRegistry } from '../../src/shared/infra/metrics';

describe('MetricsRegistry', () => {
  it('renders counters, gauges, and histograms in Prometheus 0.0.4 text format', () => {
    const registry = new MetricsRegistry();
    registry.registerCounter('http_requests_total', 'Total HTTP requests');
    registry.registerGauge('banking_db_writable', 'Whether DB is writable primary');
    registry.registerHistogram('http_request_duration_seconds', 'Request latency', [0.05, 0.25, 1]);

    registry.incCounter('http_requests_total', { service: 'shard', status: '200' });
    registry.incCounter('http_requests_total', { service: 'shard', status: '200' }, 2);
    registry.setGauge('banking_db_writable', 1, { shard: 'A' });
    registry.observeHistogram('http_request_duration_seconds', 0.03, { service: 'shard' });
    registry.observeHistogram('http_request_duration_seconds', 0.4, { service: 'shard' });

    const output = registry.render();
    expect(output).toContain('# TYPE http_requests_total counter');
    expect(output).toContain('http_requests_total{service="shard",status="200"} 3');
    expect(output).toContain('banking_db_writable{shard="A"} 1');
    expect(output).toContain('http_request_duration_seconds_bucket{le="0.05",service="shard"} 1');
    expect(output).toContain('http_request_duration_seconds_bucket{le="0.25",service="shard"} 1');
    expect(output).toContain('http_request_duration_seconds_bucket{le="1",service="shard"} 2');
    expect(output).toContain('http_request_duration_seconds_bucket{le="+Inf",service="shard"} 2');
    expect(output).toContain('http_request_duration_seconds_count{service="shard"} 2');
  });
});
