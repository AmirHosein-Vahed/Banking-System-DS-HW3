import Fastify from 'fastify';
import { z } from 'zod';
import {
  nonNegativeIntSchema,
  parseEnv,
  portSchema,
  positiveIntSchema,
} from '../../shared/infra/env';
import { createLogger } from '../../shared/infra/logger';
import { ShardMap } from '../../modules/routing/domain/shard-map';
import { HealthRegistry } from '../../modules/routing/application/health-registry';
import { ShardClient } from '../../modules/routing/adapters/shard-client';
import { CoordinatorClient } from '../../modules/coordination/adapters/coordinator-client';
import { registerGatewayRoutes } from './routes';
import { attachRequestLogging, registerErrorHandler } from '../../shared/infra/http';
import { attachConcurrencyLimit } from '../../shared/infra/concurrency';
import { attachHttpMetrics, createServiceMetrics } from '../../shared/infra/metrics';

const envSchema = z.object({
  PORT: portSchema.default(8080),
  APP_VERSION: z.string().min(1).default('0.2.0'),
  REPLICA_ID: z.string().min(1).default('gateway'),
  SHARD_MAP_PATH: z.string().min(1).default('./config/shard-map.yaml'),
  COORDINATOR_URL: z.string().url(),
  INTERNAL_TOKEN: z.string().min(1),
  MAX_CONCURRENT_REQUESTS: positiveIntSchema.default(200),
  HEALTH_INTERVAL_MS: positiveIntSchema.default(2000),
  HEALTH_TIMEOUT_MS: positiveIntSchema.default(500),
  HEALTH_FAILURE_THRESHOLD: positiveIntSchema.default(3),
  HEALTH_PROBE_PATH: z.string().min(1).default('/healthz'),
  SHARD_REQUEST_TIMEOUT_MS: positiveIntSchema.default(5000),
  COORDINATOR_REQUEST_TIMEOUT_MS: positiveIntSchema.default(20_000),
  SHUTDOWN_DRAIN_MS: nonNegativeIntSchema.default(0),
  LOG_LEVEL: z.string().default('info'),
});

async function main(): Promise<void> {
  const env = parseEnv(envSchema);
  const logger = createLogger({
    service: 'gateway',
    replica: env.REPLICA_ID,
    version: env.APP_VERSION,
    level: env.LOG_LEVEL,
  });
  const shardMap = ShardMap.load(env.SHARD_MAP_PATH);
  logger.info(
    { version: shardMap.version, fingerprint: shardMap.fingerprint(), ranges: shardMap.describeRanges() },
    'shard map loaded',
  );

  const health = new HealthRegistry({
    shardMap,
    intervalMs: env.HEALTH_INTERVAL_MS,
    timeoutMs: env.HEALTH_TIMEOUT_MS,
    failureThreshold: env.HEALTH_FAILURE_THRESHOLD,
    probePath: env.HEALTH_PROBE_PATH,
    logger,
  });
  await health.start();

  const shardClient = new ShardClient({
    health,
    internalToken: env.INTERNAL_TOKEN,
    timeoutMs: env.SHARD_REQUEST_TIMEOUT_MS,
    logger,
  });
  const coordinatorClient = new CoordinatorClient({
    baseUrl: env.COORDINATOR_URL,
    internalToken: env.INTERNAL_TOKEN,
    timeoutMs: env.COORDINATOR_REQUEST_TIMEOUT_MS,
  });

  const metrics = createServiceMetrics({
    service: 'gateway',
    version: env.APP_VERSION,
    replica: env.REPLICA_ID,
  });
  metrics.registerGauge(
    'banking_gateway_shard_healthy_replicas',
    'Number of healthy shard endpoints tracked by the gateway',
  );

  const app = Fastify({
    logger: false,
    bodyLimit: 64 * 1024,
    requestTimeout: 30_000,
    connectionTimeout: 10_000,
  });
  attachRequestLogging(app, logger);
  attachHttpMetrics(app, metrics, 'gateway', env.APP_VERSION, () => {
    const counts = new Map<string, number>();
    for (const shard of shardMap.allShards()) {
      counts.set(shard.id, 0);
    }
    for (const replica of health.snapshot()) {
      if (replica.healthy) {
        counts.set(replica.shardId, (counts.get(replica.shardId) ?? 0) + 1);
      }
    }
    for (const [shardId, count] of counts.entries()) {
      metrics.setGauge('banking_gateway_shard_healthy_replicas', count, { shard: shardId });
    }
  });
  attachConcurrencyLimit(app, env.MAX_CONCURRENT_REQUESTS);
  registerErrorHandler(app, logger);

  let shuttingDown = false;

  app.get('/healthz', async () => ({
    status: 'ok',
    service: 'gateway',
    replica: env.REPLICA_ID,
    version: env.APP_VERSION,
  }));
  app.get('/readyz', async (_request, reply) => {
    if (shuttingDown) {
      return reply.status(503).send({
        status: 'draining',
        service: 'gateway',
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
      });
    }
    const summary = health.snapshot();
    const shards = [...new Set(summary.map((replica) => replica.shardId))];
    const missing = shards.filter(
      (shardId) => !summary.some((replica) => replica.shardId === shardId && replica.healthy),
    );
    if (missing.length > 0) {
      return reply.status(503).send({
        status: 'degraded',
        service: 'gateway',
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
        shardsWithoutHealthyReplica: missing,
      });
    }
    return {
      status: 'ok',
      service: 'gateway',
      replica: env.REPLICA_ID,
      version: env.APP_VERSION,
    };
  });

  registerGatewayRoutes(app, {
    shardMap,
    shardClient,
    coordinatorClient,
    health,
    appVersion: env.APP_VERSION,
  });

  const shutdown = async (signal: string): Promise<void> => {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;
    logger.info({ signal, drainMs: env.SHUTDOWN_DRAIN_MS }, 'draining gateway before shutdown');
    if (env.SHUTDOWN_DRAIN_MS > 0) {
      await new Promise((resolve) => setTimeout(resolve, env.SHUTDOWN_DRAIN_MS));
    }
    health.stop();
    await app.close().catch(() => undefined);
    process.exit(0);
  };
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  process.on('SIGINT', () => void shutdown('SIGINT'));

  await app.listen({ port: env.PORT, host: '0.0.0.0' });
  logger.info(
    { port: env.PORT, version: env.APP_VERSION, replicas: health.snapshot() },
    'gateway listening',
  );
}

main().catch((error) => {
  process.stderr.write(
    `[gateway] failed to start: ${error instanceof Error ? error.stack ?? error.message : String(error)}\n`,
  );
  process.exit(1);
});
