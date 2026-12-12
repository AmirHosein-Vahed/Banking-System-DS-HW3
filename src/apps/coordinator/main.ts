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
import { PgTxJournal } from '../../modules/coordination/adapters/pg-tx-journal';
import { HttpParticipantClient } from '../../modules/coordination/adapters/participant-client';
import { CoordinatorService } from '../../modules/coordination/application/coordinator-service';
import { registerCoordinatorRoutes } from '../../modules/coordination/adapters/http-routes';
import { createFaultInjector } from '../../modules/coordination/adapters/faults';
import { attachRequestLogging, registerErrorHandler } from '../../shared/infra/http';
import { attachConcurrencyLimit } from '../../shared/infra/concurrency';
import { attachHttpMetrics, createServiceMetrics } from '../../shared/infra/metrics';

const envSchema = z.object({
  PORT: portSchema.default(8081),
  APP_VERSION: z.string().min(1).default('0.2.0'),
  REPLICA_ID: z.string().min(1).default('coordinator'),
  DATABASE_URL: z.string().min(1),
  SHARD_MAP_PATH: z.string().min(1).default('./config/shard-map.yaml'),
  INTERNAL_TOKEN: z.string().min(1),
  PREPARE_TIMEOUT_MS: positiveIntSchema.default(5000),
  RESOLVER_INTERVAL_MS: positiveIntSchema.default(5000),
  DB_POOL_SIZE: positiveIntSchema.default(10),
  MAX_CONCURRENT_REQUESTS: positiveIntSchema.default(200),
  SHUTDOWN_DRAIN_MS: nonNegativeIntSchema.default(0),
  LOG_LEVEL: z.string().default('info'),
  FAULTS: z.string().optional(),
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
    service: 'coordinator',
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

  const journal = new PgTxJournal(pool);
  const transport = new HttpParticipantClient({
    shardMap,
    internalToken: env.INTERNAL_TOKEN,
    timeoutMs: env.PREPARE_TIMEOUT_MS,
    logger,
  });
  const faults = createFaultInjector(env.FAULTS, (message, fields) =>
    logger.warn({ event: 'fault', ...fields }, message),
  );
  const service = new CoordinatorService(journal, transport, shardMap, faults, logger);

  const metrics = createServiceMetrics({
    service: 'coordinator',
    version: env.APP_VERSION,
    replica: env.REPLICA_ID,
  });
  metrics.registerGauge(
    'banking_db_available',
    'Whether the coordinator database is reachable (1=reachable, 0=unavailable)',
  );
  metrics.registerGauge(
    'banking_db_writable',
    'Whether the coordinator database is a writable primary (1=primary, 0=read-only or unavailable)',
  );
  metrics.registerGauge(
    'banking_coordinator_transactions_by_state',
    'Current count of 2PC transactions in tx_journal grouped by state',
  );
  metrics.registerCounter(
    'banking_coordinator_recovery_sweeps_total',
    'Total coordinator recovery sweeps executed',
  );

  const app = Fastify({
    logger: false,
    bodyLimit: 64 * 1024,
    requestTimeout: 30_000,
  });
  attachRequestLogging(app, logger);
  attachHttpMetrics(app, metrics, 'coordinator', env.APP_VERSION, async () => {
    const dbState = await checkDatabaseWritable(pool);
    metrics.setGauge('banking_db_available', dbState === 'unavailable' ? 0 : 1, {
      service: 'coordinator',
    });
    metrics.setGauge('banking_db_writable', dbState === 'primary' ? 1 : 0, {
      service: 'coordinator',
    });
    if (dbState !== 'unavailable') {
      try {
        const rows = await pool.query<{ state: string; count: string }>(
          'SELECT state, count(*)::text AS count FROM tx_journal GROUP BY state',
        );
        for (const row of rows.rows) {
          metrics.setGauge('banking_coordinator_transactions_by_state', Number(row.count), {
            state: row.state,
          });
        }
      } catch {
        // Keep last observed values if table is not yet bootstrapped.
      }
    }
  });
  attachConcurrencyLimit(app, env.MAX_CONCURRENT_REQUESTS);
  registerErrorHandler(app, logger);

  let initialSweepDone = false;
  let shuttingDown = false;

  app.get('/healthz', async () => ({
    status: 'ok',
    service: 'coordinator',
    replica: env.REPLICA_ID,
    version: env.APP_VERSION,
  }));
  app.get('/readyz', async (_request, reply) => {
    if (shuttingDown) {
      return reply.status(503).send({
        status: 'draining',
        service: 'coordinator',
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
      });
    }
    const dbState = await checkDatabaseWritable(pool);
    if (dbState !== 'primary') {
      logger.error({ dbState }, 'coordinator readiness check failed');
      return reply.status(503).send({
        status: 'error',
        service: 'coordinator',
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
        database: dbState,
      });
    }
    if (!initialSweepDone) {
      return reply.status(503).send({
        status: 'starting',
        service: 'coordinator',
        replica: env.REPLICA_ID,
        version: env.APP_VERSION,
        recovery: 'in_progress',
      });
    }
    return {
      status: 'ok',
      service: 'coordinator',
      replica: env.REPLICA_ID,
      version: env.APP_VERSION,
      database: 'ok',
      databaseRole: 'primary',
      recovery: 'complete',
    };
  });

  registerCoordinatorRoutes(app, {
    service,
    journal,
    internalToken: env.INTERNAL_TOKEN,
  });

  const runRecovery = async (reason: string): Promise<void> => {
    try {
      const count = await service.resolveOnce();
      metrics.incCounter('banking_coordinator_recovery_sweeps_total', { result: 'ok', reason });
      if (count > 0) {
        logger.info({ event: 'recovery.sweep', count, reason }, 'recovery sweep processed transactions');
      }
    } catch (error) {
      metrics.incCounter('banking_coordinator_recovery_sweeps_total', { result: 'error', reason });
      logger.error({ event: 'recovery.sweep_failed', reason, err: error }, 'recovery sweep failed');
    }
  };

  await runRecovery('startup');
  initialSweepDone = true;
  const resolver = setInterval(() => {
    void runRecovery('interval');
  }, env.RESOLVER_INTERVAL_MS);
  resolver.unref();

  const shutdown = async (signal: string): Promise<void> => {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;
    logger.info({ signal, drainMs: env.SHUTDOWN_DRAIN_MS }, 'draining coordinator before shutdown');
    clearInterval(resolver);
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
  logger.info(
    { port: env.PORT, version: env.APP_VERSION, faults: env.FAULTS ?? '' },
    'coordinator listening',
  );
}

main().catch((error) => {
  process.stderr.write(
    `[coordinator] failed to start: ${error instanceof Error ? error.stack ?? error.message : String(error)}\n`,
  );
  process.exit(1);
});
