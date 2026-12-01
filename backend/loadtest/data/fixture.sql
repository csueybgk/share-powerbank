-- =============================================================
-- 压测数据基线：S1 计费引擎 / S2 缓存三防
--
-- 执行（库名以 Nacos 里 share-rule 的 datasource 为准，本项目是 share-rule）：
--   mysql -h127.0.0.1 -uroot -p share-rule < loadtest/data/fixture.sql
--
-- 设计原则：**不覆盖已有数据**
--   1. id=1 只在不存在时插入（用下面的 DRL 文本）；
--   2. id=2~5 从 id=1 复制，用于 S2「雪崩」场景（多个 key 同时过期）；
--   3. 重复执行是幂等的（ON DUPLICATE KEY UPDATE 不做任何修改）。
--
-- 注意：rule 字段必须是 package / import / global / rule 全量 DRL，
--       DroolsHelper 会把它原样写进 KieFileSystem 再编译。
-- =============================================================

SET NAMES utf8mb4;

CREATE TABLE IF NOT EXISTS `fee_rule` (
  `id`          bigint       NOT NULL AUTO_INCREMENT COMMENT '规则ID',
  `name`        varchar(100) DEFAULT NULL COMMENT '规则名称',
  `rule`        longtext     COMMENT 'Drools 规则代码',
  `description` varchar(500) DEFAULT NULL COMMENT '规则描述',
  `status`      char(1)      DEFAULT '1' COMMENT '状态（1有效 2关闭）',
  `create_time` datetime     DEFAULT NULL,
  `create_by`   varchar(64)  DEFAULT NULL,
  `update_time` datetime     DEFAULT NULL,
  `update_by`   varchar(64)  DEFAULT NULL,
  `del_flag`    char(1)      DEFAULT '0',
  `remark`      varchar(500) DEFAULT NULL,
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='费用规则表';

SET @drl = 'package  com.share.rules

import com.share.rules.domain.FeeRuleRequest;
import com.share.rules.domain.FeeRuleResponse;

global FeeRuleResponse feeRuleResponse;

rule "前5分钟免费"
    salience 10
    no-loop true
    when
        $rule:FeeRuleRequest(durations >= 0)
    then
        feeRuleResponse.setFreeDescription("前5分钟免费");
        feeRuleResponse.setTotalAmount(0.0);
        feeRuleResponse.setFreePrice(0.0);
        feeRuleResponse.setExceedPrice(0.0);
        System.out.println("前5分钟免费");
end

rule "每1小时3元，24小时35"
    salience 10
    no-loop true
    when
        $rule:FeeRuleRequest(durations > 5 && (durations - 5) <= 24*60)
    then
        int hour = ($rule.getDurations() - 5)/60;
        double exceedPrice = (hour + 1) * 3.0;
        if(exceedPrice > 35.0) {
            exceedPrice = 35.0;
        }
        feeRuleResponse.setFreeDescription("前5分钟免费");
        feeRuleResponse.setTotalAmount(exceedPrice);
        feeRuleResponse.setFreePrice(0.0);
        feeRuleResponse.setExceedPrice(exceedPrice);
        int minute = $rule.getDurations() - 5;
        feeRuleResponse.setExceedDescription("去除免费时长5分钟，计费时长："+ minute + "分钟");
        System.out.println("24小时内费用：" + exceedPrice + "元");
end

rule "超24小时99元"
    salience 10
    no-loop true
    when
        $rule:FeeRuleRequest((durations - 5) > 24*60)
    then
        feeRuleResponse.setFreeDescription("前5分钟免费");
        feeRuleResponse.setTotalAmount(99.0);
        feeRuleResponse.setFreePrice(0.0);
        feeRuleResponse.setExceedPrice(99.0);
        int minute = $rule.getDurations() - 5;
        feeRuleResponse.setExceedDescription("去除免费时长5分钟，计费时长："+ minute + "分钟，超24小时");
        System.out.println("超24小时99元");
end
';

-- 1) id=1 不存在时才插入
INSERT INTO fee_rule (id, name, rule, description, status, create_time, create_by, del_flag, remark)
SELECT 1, '标准计费规则-1', @drl,
       '前5分钟免费，每1小时3元，24小时封顶35元，超24小时99元',
       '1', NOW(), 'loadtest', '0', 'loadtest fixture'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM fee_rule WHERE id = 1);

-- 2) id=2~5 从 id=1 复制（已存在则跳过）
INSERT INTO fee_rule (id, name, rule, description, status, create_time, create_by, del_flag, remark)
SELECT 2, '标准计费规则-2', r.rule, r.description, r.status, NOW(), 'loadtest', r.del_flag, 'loadtest fixture'
FROM (SELECT rule, description, status, del_flag FROM fee_rule WHERE id = 1) r
ON DUPLICATE KEY UPDATE id = id;

INSERT INTO fee_rule (id, name, rule, description, status, create_time, create_by, del_flag, remark)
SELECT 3, '标准计费规则-3', r.rule, r.description, r.status, NOW(), 'loadtest', r.del_flag, 'loadtest fixture'
FROM (SELECT rule, description, status, del_flag FROM fee_rule WHERE id = 1) r
ON DUPLICATE KEY UPDATE id = id;

INSERT INTO fee_rule (id, name, rule, description, status, create_time, create_by, del_flag, remark)
SELECT 4, '标准计费规则-4', r.rule, r.description, r.status, NOW(), 'loadtest', r.del_flag, 'loadtest fixture'
FROM (SELECT rule, description, status, del_flag FROM fee_rule WHERE id = 1) r
ON DUPLICATE KEY UPDATE id = id;

INSERT INTO fee_rule (id, name, rule, description, status, create_time, create_by, del_flag, remark)
SELECT 5, '标准计费规则-5', r.rule, r.description, r.status, NOW(), 'loadtest', r.del_flag, 'loadtest fixture'
FROM (SELECT rule, description, status, del_flag FROM fee_rule WHERE id = 1) r
ON DUPLICATE KEY UPDATE id = id;

-- 自检：应有 5 行
SELECT id, name, status, CHAR_LENGTH(rule) AS rule_len FROM fee_rule WHERE id BETWEEN 1 AND 5;
