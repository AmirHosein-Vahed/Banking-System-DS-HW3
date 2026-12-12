import Fastify from 'fastify';
import { Pool } from 'pg';
import { z } from 'zod';
import {
  nonNegativeIntSchema,
  parseEnv,
  portSchema,
  positiveIntSchema,
} from '../../shared/infra/env';
import { createLogger } from '../../shared/infra/logger';
import { ShardMap } from '../../modules/routing/domain/shard-map';
import { PgAccountStore } from '../../modules/accounts/adapters/pg-account-store';
import { registerAccountRoutes } from '../../modules/accounts/adapters/http-routes';
import { ParticipantService } from '../../modules/participation/application/participant-service';
import { registerParticipantRoutes } from '../../modules/participation/adapters/http-routes';
import {
  attachRequestLogging,
  registerErrorHandler,
} from '../../shared/infra/http';
import {
  attachConcurrencyLimit,
  attachReplicaHeader,
} from '../../shared/infra/concurrency';
import { attachHttpMetrics, createServiceMetrics } from '../../shared/infra/metrics';

const envSchema = z.object({
  PORT: portSchema.default(8080),
  APP_VERSION: z.string().min(1).default('0.2.0'),
  SHARD_ID: z.string().regex(/^[A-Z]$/),
  REPLICA_ID: z.string().min(1),
  DATABASE_URL: z.string().min(1),
  SHARD_MAP_PATH: z.string().min(1).default('./config/shard-map.yaml'),
  INTERNAL_TOKEN: z.string().min(1),
  MAX_CONCURRENT_REQUESTS: positiveIntSchema.default(100),
  DB_POOL_SIZE: positiveIntSchema.default(10),
  SHUTDOWN_DRAIN_MS: nonNegativeIntSchema.default(0),
  LOG_LEVEL: z.string().default('info'),
});

async function checkDatabaseWritable(pool: Pool): Promise<'primary' | 'read_only' | 'unavailable'> {
  try {
    const result = await pool.query<{ is_primary: boolean }>(
      'SELECT NOT pg_is_in_recovery() AS is_primary',
    );
    return result.rows[0]?.is_primary === true ? 'primary' : 'read_only';
  } catch {
    return 'unavailable';
  }
}

async function main(): Promise<void> {
  const env = parseEnv(envSchema);
  const logger = createLogger({
    service: 'shard',
    shard: env.SHARD_ID,
    replica: env.REPLICA_ID,
    version: env.APP_VERSION,
    level: env.LOG_LEVEL,
  });
  const shardMap = ShardMap.load(env.SHARD_MAP_PATH);
  logger.info(
    { version: shardMap.version, fingerprint: shardMap.fingerprint(), ranges: shardMap.describeRanges() },
    'shard map loaded',
  );

  const pool = new Pool({
    connectionString: env.DATABASE_URL,
    max: env.DB_POOL_SIZE,
    statement_timeout: 10_000,
    connectionTimeoutMillis: 3_000,
    idleTimeoutMillis: 10_000,
  });
  pool.on('error', (error) => logger.error({ err: error }, 'idle database client error'));

  const store = new PgAccountStore(pool, env.SHARD_ID, shardMap);
  const participants = new ParticipantService({
    pool,
    shardId: env.SHARD_ID,
    shardMap,
    // Leave at least two connections for COMMIT/ROLLBACK PREPARED resolution.
    maxConcurrentPrepares: Math.max(2, env.DB_POOL_SIZE - 3),
  });

  const metrics = createServiceMetrics({
    service: 'shard',
    version: env.APP_VERSION,
    replica: env.REPLICA_ID,
    shard: env.SHARD_ID,
  });
  metrics.registerGauge(
    'banking_db_available',
    'Whether the shard database is reachable (1=reachable, 0=unavailable)',
  );
  metrics.registerGauge(
    'banking_db_writable',
    'Whether the shard database is a writable primary (1=primary, 0=read-only or unavailable)',
  );

  const app = Fastify({
    logger: false,
    bodyLimit: 64 * 1024,
    requestTimeout: 20_000,
    connectionTimeout: 10_000,
  });

  attachRequestLogging(app, logger);
  attachHttpMetrics(app, metrics, 'shard', env.APP_VERSION, async () => {
    const dbState = await checkDatabaseWritable(pool);
    metrics.setGauge('banking_db_available', dbState === 'unavailable' ? 0 : 1, {
      service: 'shard',
      shard: env.SHARD_ID,
    });
    metrics.setGauge('banking_db_writable', dbState === 'primary' ? 1 : 0, {
      service: 'shard',
      shard: env.SHARD_ID,
    });
  });
  attachConcurrencyLimit(app, env.MAX_CONCURRENT_REQUESTS);
  attachReplicaHeader(app, env.REPLICA_ID);
  registerErrorHandler(app, logger);

  let shuttingDown = false;

  // Application liveness: intentionally independent of database availability.
  app.get('/healthz', async () => ({
    status: 'ok',
    service: 'shard',
    shard: env.SHARD_ID,
    replica: env.REPLICA_ID,
    version: env.APP_VERSION,
  }));

  // Readiness: distinguishes DB availability & writable primary status from app liveness.
  app.get('/readyz', async (_request, reply) => {
    if (shuttingDown) {
      return reply.status(503).send({
        status: 'draining',
        service: 'shard',
        shard: env.SHARD_ID,
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
      });
    }
    const dbState = await checkDatabaseWritable(pool);
    if (dbState === 'primary') {
      return {
        status: 'ok',
        service: 'shard',
        shard: env.SHARD_ID,
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
        database: 'ok',
        databaseRole: 'primary',
      };
    }
    logger.error({ dbState }, 'readiness check failed');
    return reply.status(503).send({
      status: 'error',
      service: 'shard',
      shard: env.SHARD_ID,
      replica: env.REPLICA_ID,
      version: env.APP_VERSION,
      database: dbState,
    });
  });

  registerAccountRoutes(app, { store, internalToken: env.INTERNAL_TOKEN });
  registerParticipantRoutes(app, { service: participants, internalToken: env.INTERNAL_TOKEN });

  const shutdown = async (signal: string): Promise<void> => {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;
    logger.info({ signal, drainMs: env.SHUTDOWN_DRAIN_MS }, 'draining shard replica before shutdown');
    if (env.SHUTDOWN_DRAIN_MS > 0) {
      await new Promise((resolve) => setTimeout(resolve, env.SHUTDOWN_DRAIN_MS));
    }
    await app.close().catch(() => undefined);
    await pool.end().catch(() => undefined);
    process.exit(0);
  };
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  process.on('SIGINT', () => void shutdown('SIGINT'));

  await app.listen({ port: env.PORT, host: '0.0.0.0' });
  logger.info({ port: env.PORT, version: env.APP_VERSION }, 'shard replica listening');
}

main().catch((error) => {
  process.stderr.write(
    `[shard] failed to start: ${error instanceof Error ? error.stack ?? error.message : String(error)}\n`,
  );
  process.exit(1);
});
