package ru.itmo.ipkn.yuriufimtsev.service.rateplan.service;

import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;
import ru.itmo.ipkn.yuriufimtsev.service.rateplan.model.OutboxEvent;
import ru.itmo.ipkn.yuriufimtsev.service.rateplan.model.OutboxStatus;
import ru.itmo.ipkn.yuriufimtsev.service.rateplan.repository.OutboxRepository;

import java.util.List;
import java.util.concurrent.TimeUnit;

@Slf4j
@Component
@RequiredArgsConstructor
public class OutboxPublisher {

    private static final String TOPIC = "rateplan-events";
    private static final int BATCH_SIZE = 100;
    private static final long SEND_TIMEOUT_SECONDS = 10;

    private final OutboxRepository outboxRepository;
    private final KafkaTemplate<String, String> kafkaTemplate;

    @Scheduled(fixedDelay = 5000)
    @Transactional
    public void publishPendingEvents() {
        List<OutboxEvent> events = outboxRepository.lockNextBatch(OutboxStatus.NEW.name(), BATCH_SIZE);

        for (OutboxEvent event : events) {
            try {
                kafkaTemplate.send(TOPIC, event.getAggregateId(), event.getEventType() + ":" + event.getPayload())
                        .get(SEND_TIMEOUT_SECONDS, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            } catch (Exception e) {
                log.warn("Failed to publish event {}, will retry later: {}", event.getId(), e.getMessage());
                return;
            }
            log.info("Published event to Kafka: type={}, aggregateId={}", event.getEventType(), event.getAggregateId());
            event.setStatus(OutboxStatus.SENT);
            outboxRepository.save(event);
        }
    }
}
