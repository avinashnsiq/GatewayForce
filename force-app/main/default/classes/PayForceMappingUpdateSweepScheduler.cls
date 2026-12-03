/**
 * PayForceMappingUpdateSweepScheduler
 * =====================================
 * Runs PayForceMappingUpdateSweepBatch every few minutes, so a mapped amount field catches up
 * quickly even when it missed the synchronous and event-based paths - see
 * PayForceMappingUpdateHandler's own header. Deploying this class does not schedule it - that is a
 * one-time org action, not a metadata deploy:
 *
 *   System.schedule('PayForce Mapping Update Sweep', '0 0/5 * * * ?', new PayForceMappingUpdateSweepScheduler());
 *
 * Check Setup > Scheduled Jobs for "PayForce Mapping Update Sweep" before re-running this line -
 * scheduling it twice queues two overlapping sweeps, which is harmless (Mapping_Applied__c stops
 * either from double-applying) but pointless.
 */
public without sharing class PayForceMappingUpdateSweepScheduler implements Schedulable {
    public void execute(SchedulableContext context) {
        Database.executeBatch(new PayForceMappingUpdateSweepBatch());
    }
}
