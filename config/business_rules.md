
# Couple360 SQL 业务规则与完整 BizText（最终版）

## 目录
1. 数据库与通用规则
2. 用户主表（t_users）
3. 情侣绑定体系（t_lovers）
4. 支付体系（t_payment_order）
5. 渠道归因体系（t_adjust_data）
6. 关键 ER 关系（Join 规则）
7. CTE 结构要求（避免金额翻倍）
8. 必须遵守的 SQL 模板（示例）
9. 典型业务场景解析
10. 自然语言转 SQL 的模型规范要求

---

## 1. 数据库与通用规则

- 当前数据库：**couple360**
- 所有 SQL 只能使用当前 schema，禁止跨库。
- 时间戳均为 **UTC 秒级 Unix 时间戳**，必须统一转为北京时间（UTC - 8 小时）。
- 禁止写 `col - 28800`，必须使用：
  ```
  DATE(DATE_ADD(FROM_UNIXTIME(col), INTERVAL -8 HOUR))
  ```

---

## 2. 用户主表（t_users）

### 正常用户（必须强制过滤）
- `status = 1` 才是有效用户  
- 所有报表、分析、绑定、付费相关统计必须强制过滤掉 `status != 1`

### 时间字段
- `create_time`（注册时间）：UTC 秒级
- 统计维度（每日注册）需使用：
  ```
  DATE(DATE_ADD(FROM_UNIXTIME(create_time), INTERVAL -8 HOUR))
  ```

---

## 3. 情侣绑定体系（t_lovers）

### 成功绑定规则（必须全部满足）
1. `l.status = 1`
2. 双方用户必须是正常用户（t_users.status = 1）
3. 记录结构：
   - `first_user_id`
   - `second_user_id`

### 绑定时间
- 字段 `create_time` 为 UTC 时间戳  
- 必须转为北京时间后再计算绑定时差等指标

---

## 4. 支付体系（t_payment_order）

### 成功订单
- `state = 1`

### 金额规则（强制）
- `price` 单位为 **分**
- 所有展示必须转成元：`price / 100`

### 时间字段
- `pay_time`：UTC 秒级，需要统一转北京时间

---

## 5. 渠道归因体系（t_adjust_data）

### 渠道映射（固定）
根据 `tracker_name` 前 6 个字符：

| Tracker | 渠道 |
|--------|------|
| Organi | Organic |
| Unattr | Facebook |
| tiktok | TikTok |
| Google | Google |
| Apple  | ASA |

### 取第一条注册事件（强制）
```
ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY id ASC)
```

---

## 6. 关键 ER 关系（Join 规则）

### 必须遵守，禁止随意新造字段与 Join 条件

#### 用户 ↔ 支付
```
u.id = o.user_id
o.state = 1
```

#### 用户 ↔ 情侣绑定
```
u.id = l.first_user_id OR u.id = l.second_user_id
```
同时需要检查：
- l.status = 1  
- 双方用户 status = 1

---

## 7. CTE 结构要求（避免金额翻倍）

🔥 **所有涉及绑定 + 支付的 SQL 必须使用 CTE 或分组子查询**  
**禁止 lovers 与 payment 同层 join，然后直接 sum price（会金额翻倍）**

### 错误示例（会放大金额）
```
LEFT JOIN t_lovers l ...
LEFT JOIN t_payment_order p ...
SUM(p.price)   -- ❌ 会重复累计
```

### 正确结构（必须遵循）
需要分成三层：

#### 1）reg：按用户 + 注册日期定义统计基础粒度  
#### 2）bind_stats：只处理绑定相关  
#### 3）pay_stats：只处理支付相关  
#### 4）最终再 JOIN，避免金额放大

---

## 8. 必须遵守的 SQL 模板（示例）

```sql
WITH reg AS (
  SELECT 
    u.id AS user_id,
    DATE(DATE_ADD(FROM_UNIXTIME(u.create_time), INTERVAL -8 HOUR)) AS reg_date
  FROM t_users u
  WHERE u.status = 1
),

bind_stats AS (
  SELECT
    r.reg_date,
    COUNT(DISTINCT r.user_id) AS reg_users,
    COUNT(DISTINCT CASE WHEN l.status = 1 THEN r.user_id END) AS total_bind_users
  FROM reg r
  LEFT JOIN t_lovers l
    ON r.user_id = l.first_user_id OR r.user_id = l.second_user_id
  GROUP BY r.reg_date
),

pay_stats AS (
  SELECT
    r.reg_date,
    SUM(CASE WHEN p.state = 1 THEN p.price END) / 100 AS day_income,
    COUNT(DISTINCT CASE WHEN p.state = 1 THEN p.id END) AS day_orders
  FROM reg r
  LEFT JOIN t_payment_order p
    ON r.user_id = p.user_id
  GROUP BY r.reg_date
)

SELECT
  b.reg_date,
  b.reg_users,
  b.total_bind_users,
  p.day_income,
  p.day_orders
FROM bind_stats b
LEFT JOIN pay_stats p ON b.reg_date = p.reg_date
ORDER BY b.reg_date DESC;
```

---

## 9. 典型业务场景解析

### 示例：统计每日注册、绑定、付费、ARPU
必须分为：

1. 注册用户数（按 reg CTE）
2. 绑定人数（按 bind_stats）
3. 支付金额/订单量（按 pay_stats）
4. 最终汇总（按日期 join）

---

## 10. 自然语言转 SQL 的模型规范要求

### AI 必须严格遵循：
- 必须生成 CTE 格式 SQL（避免金额重复计算）
- 禁止 lovers + payment 同层 join
- 所有金额必须除以 100
- 时间全部转换为北京时间
- 绑定必须严格按照 lovers.status + 用户状态判断
- 禁止凭空新造字段，例如：`u.partner_id`（无此字段）
- 所有列必须带表别名：`u.col`
- 只能使用 FROM/JOIN 中定义过的别名

