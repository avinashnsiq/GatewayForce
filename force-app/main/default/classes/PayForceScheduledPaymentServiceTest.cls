/**
 * Tests for PayForceScheduledPaymentService.
 *
 * schedulePayment is a stack of independent guards in front of one insert and one System.schedule()
 * call, so each guard gets its own test, then one test proves the happy path actually books the
 * request and registers a job, and cancelScheduledPayment gets the same treatment.
 */
@IsTest
private class PayForceScheduledPaymentServiceTest {

    private static Merchant__c merchant() {
        return PayForceTestDataFactory.merchant();
    }

    private static Datetime validFuture() {
        return System.now().addDays(1);
    }

    // ------------------------------------------------------------------ schedulePayment: guards

    @IsTest
    static void zeroOrNegativeAmountIsRejected() {
        merchant();

        Test.startTest();
        Exception caughtZero;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, 0, 'USD', validFuture(), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caughtZero = e;
        }
        Exception caughtNegative;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, -10, 'USD', validFuture(), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caughtNegative = e;
        }
        Test.stopTest();

        Assert.isNotNull(caughtZero, 'A zero amount must be rejected.');
        Assert.areEqual('Enter an amount greater than zero.', caughtZero.getMessage());
        Assert.isNotNull(caughtNegative, 'A negative amount must be rejected.');
        Assert.areEqual('Enter an amount greater than zero.', caughtNegative.getMessage());
    }

    /**
     * Amount__c is a 16,2 Currency field - 14 integer digits. A value past that overflowed the
     * field at insert time and surfaced as a raw DML exception instead of a message anyone asked
     * for; this proves the explicit ceiling catches it first with a clear one.
     */
    @IsTest
    static void amountPastTheFieldsPrecisionIsRejected() {
        merchant();

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, Decimal.valueOf('100000000000000000'), 'USD', validFuture(), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'An amount past the field precision must be rejected.');
        Assert.areEqual('Enter an amount up to 99,999,999,999,999.99.', caught.getMessage());
    }

    @IsTest
    static void missingDateIsRejected() {
        merchant();

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, 25, 'USD', null, 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'A missing date must be rejected.');
        Assert.areEqual('Choose a date and time to send the payment link.', caught.getMessage());
    }

    @IsTest
    static void aDateTooSoonIsRejected() {
        merchant();

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, 25, 'USD', System.now().addMinutes(1), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'A date less than the minimum lead time must be rejected.');
        Assert.areEqual('Choose a time at least 5 minutes from now.', caught.getMessage());
    }

    @IsTest
    static void invalidEmailIsRejected() {
        merchant();

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, 25, 'USD', validFuture(), 'Invoice', 'not-an-email'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'An invalid email must be rejected.');
        Assert.areEqual('Enter a valid email address.', caught.getMessage());
    }

    @IsTest
    static void noMerchantConfiguredIsRejected() {
        // No Merchant__c inserted at all - defaultMerchant() must come back null.

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                null, 25, 'USD', validFuture(), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'Scheduling with no merchant configured must be rejected.');
        Assert.areEqual('No merchant is set up yet. Finish the Configuration Hub first.', caught.getMessage());
    }

    /** QA BUG-053: scheduling more than the record still shows as owed must be refused, and book nothing. */
    @IsTest
    static void anAmountOverTheMappedRecordsOwnBalanceIsRefused() {
        merchant();
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Schedule Guard Account', AnnualRevenue = 100);
        insert target;

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.schedulePayment(
                target.Id, 150, 'USD', validFuture(), 'Invoice', 'payer@example.com'
            );
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, '150 is more than the 100 this account still shows as owed.');
        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Request__c WHERE Related_Record_Id__c = :String.valueOf(target.Id)],
            'A refused schedule must not leave a request behind.');
    }

    @IsTest
    static void anAmountAtTheMappedRecordsOwnBalanceCanBeScheduled() {
        merchant();
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Schedule Ok Account', AnnualRevenue = 100);
        insert target;

        Test.startTest();
        PayForceScheduledPaymentService.ScheduledPayment result = PayForceScheduledPaymentService.schedulePayment(
            target.Id, 100, 'USD', validFuture(), 'Invoice', 'payer@example.com'
        );
        Test.stopTest();

        Assert.areEqual('SUCCESS', result.state, 'Exactly the amount owed is allowed.');
    }

    // ------------------------------------------------------------------ schedulePayment: happy path

    @IsTest
    static void aValidScheduleBooksTheRequestAndRegistersAJob() {
        merchant();
        Datetime scheduledMoment = validFuture();

        Test.startTest();
        PayForceScheduledPaymentService.ScheduledPayment result = PayForceScheduledPaymentService.schedulePayment(
            null, 25.005, 'usd', scheduledMoment, 'Invoice 1042', 'payer@example.com'
        );

        Assert.areEqual('SUCCESS', result.state, 'A valid schedule call succeeds.');
        Assert.isNotNull(result.paymentRequestId, 'The booked request is returned.');
        Assert.isNotNull(result.jobId, 'A job is registered for the future moment.');
        Assert.areEqual(25.01, result.amount, 'The amount is rounded half-up to two decimals.');
        Assert.areEqual('USD', result.currencyCode, 'A lower-case currency code is normalised.');

        // Read back before stopTest - stopTest runs the just-registered scheduled job
        // synchronously, and that job fulfils the request, moving it off Scheduled.
        Payment_Request__c stored = [
            SELECT Status__c, Amount__c, Recipient_Email__c, Scheduled_Date_Time__c, Scheduled_Job_Id__c
            FROM Payment_Request__c
            WHERE Id = :result.paymentRequestId
        ];
        Assert.areEqual('Scheduled', stored.Status__c, 'The request is booked as Scheduled.');
        Assert.areEqual(25.01, stored.Amount__c, 'The amount is stored as booked.');
        Assert.areEqual('payer@example.com', stored.Recipient_Email__c, 'The recipient is stored.');
        Assert.areEqual(scheduledMoment, stored.Scheduled_Date_Time__c, 'The chosen moment is stored exactly.');
        Assert.areEqual(result.jobId, stored.Scheduled_Job_Id__c, 'The job id is recorded on the request.');
        Test.stopTest();
    }

    @IsTest
    static void aBlankCurrencyFallsBackToUsd() {
        merchant();

        Test.startTest();
        PayForceScheduledPaymentService.ScheduledPayment result = PayForceScheduledPaymentService.schedulePayment(
            null, 10, null, validFuture(), 'Invoice', 'payer@example.com'
        );
        Test.stopTest();

        Assert.areEqual('USD', result.currencyCode, 'A blank currency code falls back to the default.');
    }

    // ------------------------------------------------------------------ cancelScheduledPayment

    @IsTest
    static void cancelRequiresAnId() {
        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.cancelScheduledPayment(null);
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'A null id must be rejected.');
        Assert.areEqual('Select a scheduled payment first.', caught.getMessage());
    }

    @IsTest
    static void cancelRejectsANonexistentRequest() {
        merchant();
        PayForceScheduledPaymentService.ScheduledPayment result = PayForceScheduledPaymentService.schedulePayment(
            null, 10, 'USD', validFuture(), 'Invoice', 'payer@example.com'
        );
        Id goneId = result.paymentRequestId;
        delete new Payment_Request__c(Id = goneId);

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.cancelScheduledPayment(goneId);
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'A request that no longer exists must be rejected.');
        Assert.areEqual(
            'That scheduled payment no longer exists, or you do not have access to it.', caught.getMessage()
        );
    }

    @IsTest
    static void cancelRejectsARequestThatIsNotScheduled() {
        Merchant__c m = merchant();
        Payment_Request__c sent = new Payment_Request__c(
            Merchant__c = m.Id,
            Amount__c = 10,
            Status__c = 'Sent',
            Delivery_Channel__c = 'Email',
            Recipient_Email__c = 'payer@example.com'
        );
        insert sent;

        Test.startTest();
        Exception caught;
        try {
            PayForceScheduledPaymentService.cancelScheduledPayment(sent.Id);
        } catch (AuraHandledException e) {
            caught = e;
        }
        Test.stopTest();

        Assert.isNotNull(caught, 'Only a Scheduled request may be cancelled.');
        Assert.areEqual('Only a Scheduled payment can be cancelled. This one is Sent.', caught.getMessage());
    }

    @IsTest
    static void cancelAbortsTheJobAndMarksTheRequestCancelled() {
        merchant();
        PayForceScheduledPaymentService.ScheduledPayment result = PayForceScheduledPaymentService.schedulePayment(
            null, 10, 'USD', validFuture(), 'Invoice', 'payer@example.com'
        );

        Test.startTest();
        PayForceScheduledPaymentService.cancelScheduledPayment(result.paymentRequestId);
        Test.stopTest();

        Payment_Request__c stored = [
            SELECT Status__c FROM Payment_Request__c WHERE Id = :result.paymentRequestId
        ];
        Assert.areEqual('Cancelled', stored.Status__c, 'Cancelling moves the request to Cancelled.');
    }
}
