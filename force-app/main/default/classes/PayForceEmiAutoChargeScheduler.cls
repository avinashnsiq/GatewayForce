/**
 * PayForceEmiAutoChargeScheduler
 * ================================
 * Runs PayForceEmiAutoChargeBatch once a day. Deploying this class does not schedule it - that is
 * a one-time org action, not a metadata deploy:
 *
 *   System.schedule('PayForce EMI Auto Charge', '0 0 3 * * ?', new PayForceEmiAutoChargeScheduler());
 *
 * Check Setup > Scheduled Jobs for "PayForce EMI Auto Charge" before re-running this - scheduling
 * it twice queues two daily jobs, which would charge every due plan twice a day.
 */
public without sharing class PayForceEmiAutoChargeScheduler implements Schedulable {
    public void execute(SchedulableContext context) {
        // 1: see PayForceEmiAutoChargeBatch's header for why the scope cannot be larger.
        Database.executeBatch(new PayForceEmiAutoChargeBatch(), 1);
    }
}
