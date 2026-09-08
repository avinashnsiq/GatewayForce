/**
 * PayForceScheduledLinkJob
 * -------------------------
 * Fires exactly once, at the moment a single Scheduled Payment_Request__c said it should, mints its
 * Stripe payment link through PayForceLinkService.fulfillScheduledRequest, and removes itself from
 * the job queue.
 *
 * ONE JOB PER RECORD, NOT A POLLER
 *   Every Scheduled request gets its own System.schedule() job, registered by
 *   PayForceScheduledPaymentService from that record's own Scheduled_Date_Time__c. There is no
 *   single recurring job scanning for due records - the platform's own scheduler fires each one
 *   directly, at its own moment, and nothing else has to poll or wake up in between. That also means
 *   a job for one record can never see or touch another record.
 *
 * WHY execute() NEVER LETS AN EXCEPTION ESCAPE
 *   A scheduled job that throws still completes as far as the platform is concerned - the failure is
 *   only visible in the Apex Jobs page, which nobody watches for a payment link that quietly failed
 *   to generate. Every failure is caught, written to the audit trail against the request itself, so
 *   it surfaces exactly where a person looking at that record would look.
 *
 * SELF-ABORT
 *   A one-time cron job that is not aborted lingers in the CronTrigger table forever, Completed but
 *   still there. This job removes its own row the moment it finishes, success or failure, so the
 *   list of scheduled jobs only ever shows genuinely pending work - the well-known
 *   System.abortJob(context.getTriggerId()) idiom for a self-cleaning one-time scheduled job.
 */
public with sharing class PayForceScheduledLinkJob implements Schedulable {
    private final Id requestId;

    public PayForceScheduledLinkJob(Id requestId) {
        this.requestId = requestId;
    }

    public void execute(SchedulableContext context) {
        try {
            PayForceLinkService.fulfillScheduledRequest(requestId);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceScheduledLinkJob could not fulfil ' + requestId + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            PayForceAuditLogger.log(
                'Other',
                requestId,
                'Payment_Request__c',
                'The scheduled payment link could not be generated automatically: ' + e.getMessage()
            );
        }

        if (context != null && context.getTriggerId() != null) {
            try {
                System.abortJob(context.getTriggerId());
            } catch (Exception e) {
                // Already gone, or already completing on its own. Either way there is nothing left
                // to clean up, and this must never surface as the reason the link failed to send.
                System.debug(LoggingLevel.WARN, 'PayForceScheduledLinkJob could not abort its own job - ' + e.getMessage());
            }
        }
    }
}