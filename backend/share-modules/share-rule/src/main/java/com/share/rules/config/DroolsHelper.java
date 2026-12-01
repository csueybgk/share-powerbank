package com.share.rules.config;

import org.kie.api.KieServices;
import org.kie.api.builder.KieBuilder;
import org.kie.api.builder.KieFileSystem;
import org.kie.api.builder.Message;
import org.kie.api.builder.ReleaseId;
import org.kie.api.runtime.KieContainer;
import org.kie.api.runtime.KieSession;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.util.DigestUtils;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.ConcurrentHashMap;


    // Drools 工具类：根据规则文本字符串加载 KieSession
public class DroolsHelper {

    private static final Logger log = LoggerFactory.getLogger(DroolsHelper.class);

    // 规则内容摘要 -> 已编译的容器；同一段 DRL 只编译一次
    private static final ConcurrentHashMap<String, KieContainer> CONTAINER_CACHE = new ConcurrentHashMap<>();

    // 缓存上限，防止频繁编辑规则时无界增长
    private static final int MAX_CACHED_RULES = 256;

    private DroolsHelper() {
    }

    // 动态加载 Drools 规则：仍然按规则文本运行时编译（改规则无需重启），但编译产物会按内容缓存，
    // 热更新依赖 key 变化——规则一改，摘要就变，自然落到新容器上
    public static KieSession loadForRule(String drlStr) {
        String key = DigestUtils.md5DigestAsHex(drlStr.getBytes(StandardCharsets.UTF_8));
        KieContainer kieContainer = CONTAINER_CACHE.get(key);
        if (kieContainer == null) {
            kieContainer = CONTAINER_CACHE.computeIfAbsent(key, k -> build(drlStr, k));
            evictIfNeeded();
        }
        // 从已编译的容器新建会话，开销在微秒级
        return kieContainer.newKieSession();
    }

    private static KieContainer build(String drlStr, String key) {
        KieServices kieServices = KieServices.Factory.get();

        KieFileSystem kieFileSystem = kieServices.newKieFileSystem();
        kieFileSystem.write("src/main/resources/rules/" + key + ".drl", drlStr);
        // 每条规则一个独立 ReleaseId，否则所有规则都挤在 KieRepository 的默认 module 上互相覆盖
        kieFileSystem.generateAndWritePomXML(kieServices.newReleaseId("com.share.rules", "fee-rule", key));

        // 将KieFileSystem加入到KieBuilder
        long start = System.currentTimeMillis();
        KieBuilder kieBuilder = kieServices.newKieBuilder(kieFileSystem);
        // 编译此时的builder中所有的规则
        kieBuilder.buildAll();
        if (kieBuilder.getResults().hasMessages(Message.Level.ERROR)) {
            throw new RuntimeException("Build Errors:\n" + kieBuilder.getResults().toString());
        }

        ReleaseId releaseId = kieBuilder.getKieModule().getReleaseId();
        log.info("Drools 规则编译完成 key={} releaseId={} 耗时={}ms", key, releaseId, System.currentTimeMillis() - start);
        return kieServices.newKieContainer(releaseId);
    }

    private static void evictIfNeeded() {
        if (CONTAINER_CACHE.size() <= MAX_CACHED_RULES) {
            return;
        }
        CONTAINER_CACHE.keySet().stream().findFirst().ifPresent(k -> {
            KieContainer removed = CONTAINER_CACHE.remove(k);
            if (removed != null) {
                removed.dispose();
            }
        });
    }
}
