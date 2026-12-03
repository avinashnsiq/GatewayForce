/**
 * PayForceScheduledPaymentService
 * --------------------------------
 * Books a payment request for a future moment and registers the one-time job that turns it into a
 * live link when that moment arrives.
 *
 * PHASE 1 SCOPE - READ THIS BEFORE EXTENDING IT
 *   Scheduling here means storing the request and generating/sending its Stripe payment link once
 *   the scheduled date and time is reached. It never charges a card or a bank account on its own -
 *   the payer still has to open the link and pay, exactly as with a link raised on demand. Nothing
 *   in this class is a substitute for that step, and nothing here should grow into one without a
 *   deliberate decision to do so.
 *
 * WHY Payment_Request__c AND NOT Payment__c
 *   A scheduled payment has not been attempted yet - there is no gateway transaction, no capture
 *   type, no payment method, because nothing has happened at the gateway. Payment__c requires all
 *   three. Payment_Request__c already models exactly this shape: an ask that has not yet been
 *   fulfilled, with a status lifecycle (now Draft, Sent, Scheduled, Paid, Expired, Cancelled) built
 *   for it. Scheduled slots into that lifecycle rather than forcing placeholder values onto fields
 *   that describe a transaction which has not happened.
 *
 * ONE JOB PER RECORD
 *   schedulePayment inserts the request, then calls System.schedule() once, building a one-time cron
 *   expression from the record's own Scheduled_Date_Time__c. PayForceScheduledLinkJob is what
 *   actually fires; this class only ever registers or aborts it. The CronTrigger id it returns is
 *   stored on Scheduled_Job_Id__c so a later cancellation has something to abort.
 *
 * NO RECIPIENTS ARE EVER CAPTURED HERE
 *   The Schedule Payment modal asks for an amount, a moment, and a description - nothing else.
 *   PayForceLinkService.fulfillScheduledRequest therefore never emails anyone when the link is
 *   minted; it becomes available to copy from the Transactions tab, the same as an on-demand link
 *   raised with no recipients typed in.
 *
 * A KNOWN LIMITATION, STATED RATHER THAN HIDDEN
 *   Scheduled_Date_Time__c is read back through Datetime.hour()/minute()/day() etc, which resolve in
 *   the running user's own timezone; System.schedule() fires a cron expression in the org's default
 *   timezone (Setup > Company Information). For an org where every scheduler shares that timezone -
 *   the common case - the two agree. Where they do not, the link can fire at a different wall-clock
 *   moment than the one the user picked. Reconciling the two is a deliberate follow-up, not an
 *   oversight of this phase.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated internal user scheduling
 *   a payment against a record they are looking at; there is no guest path into this class.
 */
public with sharing class PayForceScheduledPaymentService {
    private static final Integer MIN_LEAD_MINUTES = 5;
    private static final String STATUS_SCHEDULED = 'Scheduled';
    private static final String STATUS_CANCELLED = 'Cancelled';
    private static final String DEFAULT_CURRENCY = 'USD';

    // Amount__c is a 16,2 Currency field - 14 integer digits. A value past this overflows the field
    // at insert time and throws a raw DML exception instead of a message anyone asked for, so this is
    // checked up front and turned into one of our own.
    private static final Decimal MAX_AMOUNT = 99999999999999.99;

    private static final String NO_MERCHANT_MESSAGE = 'No merchant is set up yet. Finish the Configuration Hub first.';
    private static final String BAD_AMOUNT_MESSAGE = 'Enter an amount greater than zero.';
    private static final String TOO_LARGE_AMOUNT_MESSAGE = 'Enter an amount up to 99,999,999,999,999.99.';
    @TestVisible private static final String OVER_OWED_TEMPLATE =
        'This schedules {0}, more than the {1} still owed on this record. Lower the amount, or update the record\'s own amount first.';
    private static final String NO_DATE_MESSAGE = 'Choose a date and time to send the payment link.';
    private static final String TOO_SOON_TEMPLATE = 'Choose a time at least {0} minutes from now.';
    private static final String NOT_FOUND_MESSAGE = 'That scheduled payment no longer exists, or you do not have access to it.';
    private static final String NOT_SCHEDULED_TEMPLATE = 'Only a Scheduled payment can be cancelled. This one is {0}.';
    private static final String BAD_EMAIL_MESSAGE = 'Enter a valid email address.';
    private static final String STATE_SUCCESS = 'SUCCESS';

    // ================================================================================
    // WRAPPER
    // ================================================================================

    public class ScheduledPayment {
        @AuraEnabled public Id paymentRequestId;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public Datetime scheduledFor;
        @AuraEnabled public String jobId;
        @AuraEnabled public String state;
    }

    // ================================================================================
    // schedulePayment
    // ================================================================================

    /**
     * @param recordId     the record the payment is being scheduled from. Null is allowed - the app
     *                     page has no record - producing an unattached request.
     * @param scheduledFor when the link is generated. Must be at least MIN_LEAD_MINUTES from now -
     *                     System.schedule() needs a genuine future moment, and a time that has
     *                     already passed by the time this reaches the server is not one.
     * @param email        where the generated link is emailed when the job fires.
     */
    @AuraEnabled
    public static ScheduledPayment schedulePayment(
        Id recordId, Decimal amount, String currencyCode, Datetime scheduledFor, String description, String email
    ) {
        if (amount == null || amount <= 0) {
            throw userError(BAD_AMOUNT_MESSAGE);
        }
        if (amount > MAX_AMOUNT) {
            throw userError(TOO_LARGE_AMOUNT_MESSAGE);
        }
        if (scheduledFor == null) {
            throw userError(NO_DATE_MESSAGE);
        }
        if (scheduledFor < System.now().addMinutes(MIN_LEAD_MINUTES)) {
            throw userError(String.format(TOO_SOON_TEMPLATE, new List<String>{ String.valueOf(MIN_LEAD_MINUTES) }));
        }
        if (String.isBlank(email) || !Pattern.matches('^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$', email)) {
            throw userError(BAD_EMAIL_MESSAGE);
        }

        Merchant__c merchant = PayForceLinkService.defaultMerchant();
        if (merchant == null) {
            throw userError(NO_MERCHANT_MESSAGE);
        }

        // The same ceiling PayForceLinkService.raiseLink holds a link to: never schedule more than
        // the source record still shows as owed. A record with no mapping has nothing to check.
        if (recordId != null) {
            Decimal owed = PayForceLinkService.currentMappedAmount(recordId);
            if (owed != null && amount > owed) {
                throw userError(String.format(OVER_OWED_TEMPLATE, new List<String>{
                    amount.setScale(2, System.RoundingMode.HALF_UP).format(),
                    owed.setScale(2, System.RoundingMode.HALF_UP).format()
                }));
            }
        }

        Decimal booked = amount.setScale(2, System.RoundingMode.HALF_UP);
        String resolvedCurrency = resolveCurrency(currencyCode);
        System.debug('testing merchant data :-'+merchant);
        Payment_Request__c request = new Payment_Request__c(
            Merchant__c = merchant.Id,
            Amount__c = booked,
            Message__c = description,
            Status__c = STATUS_SCHEDULED,
            Delivery_Channel__c = 'Email',
            Recipient_Email__c = email.trim(),
            Scheduled_Date_Time__c = scheduledFor,
            Due_Date__c = scheduledFor.date()
        );
        system.debug('record id------------- '+recordId);
        if (recordId != null) {
            request.Related_Record_Id__c = String.valueOf(recordId);
        }
        insert request;

        String jobId;
        system.debug('job id check'+jobId);
        system.debug('print request'+request);
        try {
            jobId = System.schedule(jobName(request.Id), cronExpressionFor(scheduledFor), new PayForceScheduledLinkJob(request.Id));
            system.debug('2nd jobid testing :-'+jobId);
        } catch (Exception e) {
            // The request already exists. Leaving it Scheduled with no job behind it would strand
            // it forever - nothing would ever generate its link - so it is rolled back to Cancelled,
            // a state a person can see and act on, rather than left silently unreachable.
            update new Payment_Request__c(Id = request.Id, Status__c = STATUS_CANCELLED);
            throw userError('Could not schedule the payment: ' + e.getMessage());
        }

        // Plain DML, not USER_MODE: Scheduled_Job_Id__c is new and has no FLS grant configured for
        // every profile yet, and this is bookkeeping on a record this transaction just inserted -
        // not a boundary that needs per-field enforcement.
        update new Payment_Request__c(Id = request.Id, Scheduled_Job_Id__c = jobId);

        PayForceAuditLogger.log(
            'Create',
            request.Id,
            'Payment_Request__c',
            'Payment of ' + resolvedCurrency + ' ' + booked.format() + ' scheduled for ' +
                scheduledFor.format('d MMMM yyyy, h:mm a') + '. Job ' + jobId + '.'
        );

        ScheduledPayment out = new ScheduledPayment();
        out.paymentRequestId = request.Id;
        out.amount = booked;
        out.currencyCode = resolvedCurrency;
        out.scheduledFor = scheduledFor;
        out.jobId = jobId;
        out.state = STATE_SUCCESS;
        return out;
    }

    // ================================================================================
    // cancelScheduledPayment
    // ================================================================================

    /** Aborts the pending job, if any, and moves the request to Cancelled. Only Scheduled may be cancelled. */
    @AuraEnabled
    public static void cancelScheduledPayment(Id paymentRequestId) {
        if (paymentRequestId == null) {
            throw userError('Select a scheduled payment first.');
        }

        // Plain query, not WITH USER_MODE: Scheduled_Job_Id__c is new and has no FLS grant
        // configured for every profile yet, matching the plain DML below it.
        List<Payment_Request__c> found = [
            SELECT Id, Status__c, Scheduled_Job_Id__c
            FROM Payment_Request__c
            WHERE Id = :paymentRequestId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            throw userError(NOT_FOUND_MESSAGE);
        }
        Payment_Request__c request = found[0];
        if (request.Status__c != STATUS_SCHEDULED) {
            throw userError(
                String.format(NOT_SCHEDULED_TEMPLATE, new List<String>{ String.valueOf(request.Status__c) })
            );
        }

        if (String.isNotBlank(request.Scheduled_Job_Id__c)) {
            try {
                System.abortJob(request.Scheduled_Job_Id__c);
            } catch (Exception e) {
                // Already fired, or already gone - either way the record itself is still ours to
                // update, and a job that no longer exists is not a reason to refuse the cancellation.
                System.debug(LoggingLevel.WARN, 'Could not abort job ' + request.Scheduled_Job_Id__c + ' - ' + e.getMessage());
            }
        }

        update new Payment_Request__c(Id = paymentRequestId, Status__c = STATUS_CANCELLED);
        PayForceAuditLogger.log('Update', paymentRequestId, 'Payment_Request__c', 'Scheduled payment cancelled before it fired.');
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    private static String jobName(Id requestId) {
        return 'GatewayForce Scheduled Payment ' + requestId;
    }

    /**
     * Salesforce's 7-field cron format: Seconds Minutes Hours Day-of-month Month Day-of-week Year.
     * Day-of-month and day-of-week are mutually exclusive - a specific day-of-month requires '?' in
     * the day-of-week slot, never both specified.
     */
    private static String cronExpressionFor(Datetime dt) {
        return dt.second() + ' ' + dt.minute() + ' ' + dt.hour() + ' ' + dt.day() + ' ' + dt.month() + ' ? ' + dt.year();
    }

    private static String resolveCurrency(String currencyCode) {
        return String.isBlank(currencyCode) ? DEFAULT_CURRENCY : currencyCode.trim().toUpperCase();
    }

    /**
     * AuraHandledException.getMessage() returns a generic "Script-thrown exception" placeholder
     * unless setMessage() is also called - see PayForceRecurringPaymentService.userError for the
     * same established pattern elsewhere in this codebase.
     */
    private static AuraHandledException userError(String message) {
        AuraHandledException ex = new AuraHandledException(message);
        ex.setMessage(message);
        return ex;
    }
}