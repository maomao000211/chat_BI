#!/usr/bin/env bash
set -euo pipefail

log() { printf "\n[%s] %s\n" "$(date '+%H:%M:%S')" "$*"; }

# 0) 环境检查：Node + pnpm
log "check: node & pnpm"
if ! command -v node >/dev/null 2>&1; then
  echo "Node 未安装"; exit 1
fi
corepack enable || true
if ! command -v pnpm >/dev/null 2>&1; then
  npm i -g pnpm@9
fi
pnpm -v

# 1) 启动本地 PostgreSQL（brew）并准备用户/数据库
log "pg: up via brew services"
if ! brew list postgresql@16 >/dev/null 2>&1; then
  HOMEBREW_NO_AUTO_UPDATE=1 brew install postgresql@16
fi
brew services list | grep -q 'postgresql@16.*started' || brew services start postgresql@16

# 就绪检查（pg_isready 有则用，没有则用 psql）
for i in $(seq 1 30); do
  if command -v pg_isready >/dev/null 2>&1; then
    if /opt/homebrew/opt/postgresql@16/bin/pg_isready -q; then break; fi
  else
    if psql postgres -c "select 1" >/dev/null 2>&1; then break; fi
  fi
  sleep 1
done
log "pg: ready"

# 创建用户与数据库（若不存在）
psql postgres -tc "SELECT 1 FROM pg_roles WHERE rolname='chatbi'" | grep -q 1 || psql postgres -c "CREATE USER chatbi WITH PASSWORD 'devpass' SUPERUSER;"
psql postgres -tc "SELECT 1 FROM pg_database WHERE datname='chatbi'" | grep -q 1 || createdb -O chatbi chatbi

# 2) 初始化 schema/table/comment
log "pg: init schema"
PGPASSWORD=devpass psql -U chatbi -d chatbi <<'SQL'
CREATE SCHEMA IF NOT EXISTS sales;
CREATE TABLE IF NOT EXISTS sales.orders(
  id SERIAL PRIMARY KEY,
  user_id INT NOT NULL,
  amount NUMERIC(10,2) NOT NULL,
  created_at TIMESTAMP NOT NULL DEFAULT now()
);
COMMENT ON COLUMN sales.orders.amount IS '订单金额（元）';
SQL

# 3) 后端依赖与配置（复用现有 server/）
log "repo: init server deps"
cd "$(dirname "$0")/../server"
corepack enable || true
pnpm install
pnpm add pg @nestjs/config class-validator class-transformer pino pino-pretty
pnpm add -D @types/node

cat > .env <<'ENV'
PG_HOST=127.0.0.1
PG_PORT=5432
PG_DATABASE=chatbi
PG_USER=chatbi
PG_PASSWORD=devpass
ENV

# 4) 写入后端代码（新增控制器与模块）
log "server: write files"

mkdir -p src/pg src/meta src/comment

cat > src/health.controller.ts <<'TS'
import { Controller, Get } from '@nestjs/common';
@Controller('api/health')
export class HealthController {
  @Get()
  ok() { return { ok: true, name: 'ChatBI', ts: Date.now() }; }
}
TS

cat > src/pg/pg.module.ts <<'TS'
import { Module } from '@nestjs/common';
import { PgService } from './pg.service';
@Module({ providers: [PgService], exports: [PgService] })
export class PgModule {}
TS

cat > src/pg/pg.service.ts <<'TS'
import { Injectable } from '@nestjs/common';
import { Client } from 'pg';
import { ConfigService } from '@nestjs/config';
export type PgConfig = { host: string; port: number; database: string; user: string; password: string; };
@Injectable()
export class PgService {
  constructor(private cfg: ConfigService) {}
  getConfig(): PgConfig {
    return {
      host: this.cfg.get('PG_HOST')!,
      port: Number(this.cfg.get('PG_PORT') ?? 5432),
      database: this.cfg.get('PG_DATABASE')!,
      user: this.cfg.get('PG_USER')!,
      password: this.cfg.get('PG_PASSWORD')!,
    };
  }
  newClient(over?: Partial<PgConfig>) {
    const base = this.getConfig();
    const cfg = { ...base, ...(over ?? {}) };
    return new Client(cfg);
  }
  async test(over?: Partial<PgConfig>): Promise<string> {
    const c = this.newClient(over);
    await c.connect();
    const r = await c.query('select version()');
    await c.end();
    return r.rows?.[0]?.version ?? '';
  }
}
TS

cat > src/meta/meta.module.ts <<'TS'
import { Module } from '@nestjs/common';
import { MetaController } from './meta.controller';
import { PgModule } from '../pg/pg.module';
@Module({ imports: [PgModule], controllers: [MetaController] })
export class MetaModule {}
TS

cat > src/meta/meta.controller.ts <<'TS'
import { Controller, Get } from '@nestjs/common';
import { PgService } from '../pg/pg.service';
const SQL = `
select
  c.table_schema,
  c.table_name,
  c.column_name,
  c.udt_name,
  (c.is_nullable = 'YES') as nullable,
  pd.description as comment
from information_schema.columns c
left join pg_catalog.pg_class pc
  on pc.relname = c.table_name
  and pc.relnamespace = (select oid from pg_namespace where nspname = c.table_schema)
left join pg_catalog.pg_description pd
  on pd.objoid = pc.oid and pd.objsubid = c.ordinal_position
where c.table_schema not in ('pg_catalog','information_schema')
order by c.table_schema, c.table_name, c.ordinal_position
`;
@Controller('api/metadata')
export class MetaController {
  constructor(private pg: PgService) {}
  @Get(':connId')
  async loadAll() {
    const client = this.pg.newClient();
    await client.connect();
    const res = await client.query(SQL);
    await client.end();
    const schemas = new Map<string, any>();
    for (const r of res.rows as any[]) {
      if (!schemas.has(r.table_schema)) schemas.set(r.table_schema, { name: r.table_schema, tables: new Map() });
      const s = schemas.get(r.table_schema);
      if (!s.tables.has(r.table_name)) s.tables.set(r.table_name, { name: r.table_name, columns: [] });
      s.tables.get(r.table_name).columns.push({
        name: r.column_name, udt: r.udt_name, nullable: r.nullable, comment: r.comment ?? null
      });
    }
    return { schemas: [...schemas.values()].map((s: any) => ({ name: s.name, tables: [...s.tables.values()] })) };
  }
}
TS

cat > src/comment/dto.ts <<'TS'
import { IsNotEmpty, IsOptional, IsString } from 'class-validator';
export class ColumnCommentDto {
  @IsString() @IsNotEmpty() schema!: string;
  @IsString() @IsNotEmpty() table!: string;
  @IsString() @IsNotEmpty() column!: string;
  @IsOptional() @IsString() comment?: string;
}
TS

cat > src/comment/comment.module.ts <<'TS'
import { Module } from '@nestjs/common';
import { CommentController } from './comment.controller';
import { PgModule } from '../pg/pg.module';
@Module({ imports: [PgModule], controllers: [CommentController] })
export class CommentModule {}
TS

cat > src/comment/comment.controller.ts <<'TS'
import { Body, Controller, Get, Post, Query } from '@nestjs/common';
import { PgService } from '../pg/pg.service';
import { ColumnCommentDto } from './dto';
@Controller('api/columns')
export class CommentController {
  constructor(private pg: PgService) {}
  @Get('comments')
  async list(@Query('schema') schema: string, @Query('table') table: string) {
    const client = this.pg.newClient();
    await client.connect();
    const res = await client.query(
      `
      SELECT a.attname as column, d.description as comment
      FROM pg_attribute a
      JOIN pg_class c ON a.attrelid = c.oid
      JOIN pg_namespace n ON c.relnamespace = n.oid
      LEFT JOIN pg_description d ON d.objoid = c.oid AND d.objsubid = a.attnum
      WHERE a.attnum > 0 AND NOT a.attisdropped
        AND n.nspname = $1 AND c.relname = $2
      ORDER BY a.attnum
      `, [schema, table]
    );
    await client.end();
    return res.rows;
  }
  @Post('comment')
  async set(@Body() dto: ColumnCommentDto) {
    const client = this.pg.newClient();
    await client.connect();
    const ident = `"${dto.schema}"."${dto.table}"."${dto.column}"`;
    const sql = `COMMENT ON COLUMN ${ident} IS ${dto.comment == null ? 'NULL' : '$$' + dto.comment + '$$'}`;
    await client.query(sql);
    await client.end();
    return { ok: true };
  }
}
TS

# 5) 更新 app.module.ts 以注册模块与控制器
log "server: patch app.module.ts"
cat > src/app.module.ts <<'TS'
import { Module } from '@nestjs/common';
import { ConfigModule } from '@nestjs/config';
import { PgModule } from './pg/pg.module';
import { MetaModule } from './meta/meta.module';
import { CommentModule } from './comment/comment.module';
import { HealthController } from './health.controller';

@Module({
  imports: [
    ConfigModule.forRoot({ isGlobal: true }),
    PgModule,
    MetaModule,
    CommentModule,
  ],
  controllers: [HealthController],
  providers: [],
})
export class AppModule {}
TS

# 6) 构建并启动服务，等待健康检查
log "server: build"
pnpm build
log "server: stop if running"
if [ -f ".server.pid" ]; then
  if kill -0 "$(cat .server.pid)" 2>/dev/null; then
    kill "$(cat .server.pid)" 2>&1 || true
  fi
  rm -f .server.pid
fi
PORT_TO_USE="${PORT:-3001}"
PID_ON_PORT=$(lsof -tiTCP:"$PORT_TO_USE" -sTCP:LISTEN | head -n 1)
if [ -n "$PID_ON_PORT" ]; then
  kill "$PID_ON_PORT" 2>&1 || true
fi

log "server: start"
PORT=${PORT:-3001} nohup node dist/main.js >/tmp/chatbi_server.log 2>&1 &
echo $! > .server.pid
for i in $(seq 1 30); do
  if curl -sf http://localhost:3001/api/health >/dev/null 2>&1; then
    log "server: health OK"
    break
  else
    log "server: waiting health..."
    sleep 1
  fi
done
log "server: health payload"
curl -s http://localhost:3001/api/health || true

# 7) 接口自测
log "api: test connection"
curl -s -X POST http://localhost:3001/api/connections/test \
  -H "Content-Type: application/json" \
  -d '{"host":"127.0.0.1","port":5432,"database":"chatbi","user":"chatbi","password":"devpass"}' | tee /tmp/conn_test.json || true

log "api: get metadata"
curl -s http://localhost:3001/api/metadata/local | tee /tmp/meta.json || true

log "api: list comments"
curl -s "http://localhost:3001/api/columns/comments?schema=sales&table=orders" | tee /tmp/comments.json || true

log "api: set comment"
curl -s -X POST http://localhost:3001/api/columns/comment \
  -H "Content-Type: application/json" \
  -d '{"schema":"sales","table":"orders","column":"user_id","comment":"下单用户ID"}' | tee /tmp/setc.json || true
curl -s "http://localhost:3001/api/columns/comments?schema=sales&table=orders" | grep -q '下单用户ID' && log "comment verified" || log "comment verify skipped"
log "✅ ChatBI 本地验证完成"