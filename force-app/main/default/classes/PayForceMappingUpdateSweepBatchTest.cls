/**
 * Tests for PayForceMappingUpdateSweepBatch - the guaranteed backstop for the mapped-amount
 * decrement. PayForceMappingUpdateHandlerTest already covers the synchronous/event paths through
 * PayForceCapturedPaymentTriggerHandler directly; these tests cover the sweep finding and applying
 * something those paths left behind, and never re-applying something already marked.
 */
@IsTest
private class PayForceMappingUpdateSweepBatchTest {

    /**
     * A Captured payment that never went through PayForceCapturedPaymentTriggerHandler's own
     * synchronous/event attempt - built with Database.insert(payment, false) after first inserting it
     * Pending and updating Mapping_Applied__c back to false, so the trigger's own transition-based
     * skip cannot have already applied it. Simplest reliable way: insert Captured directly, but with
     * the mapping temporarily disabled so the trigger's own attempt finds nothing to do, then
     * re-enable the mapping before running the batch.
     */
    private static Payment__c unSweptCapturedPayment(Merchant__c merchant, Gateway_Connection__c gateway, Id targetId, Decimal amount) {
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Amount__c = amount,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_sweep_' + targetId,
            Processed_Date__c = System.now(),
            Related_Record_Id__c = targetId
        );
        insert payment;
        return payment;
    }

    @IsTest
    static void sweepsUpAPaymentTheSynchronousPathMissed() {
        Account target = new Account(Name = 'Sweep Test Account', AnnualRevenue = 1000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        // No mapping enabled yet - the payment's own trigger-time attempt applies nothing.
        Payment__c payment = unSweptCapturedPayment(merchant, gateway, target.Id, 40);
        Assert.areEqual(1000, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'Sanity check: nothing changed yet - the mapping was not enabled at capture time.');

        // Now enable the mapping and let the sweep catch what the earlier attempt could not.
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);

        Test.startTest();
        Database.executeBatch(new PayForceMappingUpdateSweepBatch());
        Test.stopTest();

        Assert.areEqual(960, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'The sweep found the still-unmarked payment and applied it.');
        Assert.isTrue([SELECT Mapping_Applied__c FROM Payment__c WHERE Id = :payment.Id].Mapping_Applied__c,
            'Marked so a second sweep never re-applies it.');
    }

    @IsTest
    static void aPaymentAlreadyAppliedIsNeverSweptAgain() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Already Applied Account', AnnualRevenue = 500);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        // The mapping is already enabled, so the trigger's own synchronous attempt applies this one
        // immediately and marks it - exactly what the sweep must leave alone.
        Payment__c payment = unSweptCapturedPayment(merchant, gateway, target.Id, 20);
        Assert.areEqual(480, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'The synchronous path already applied this one.');

        Test.startTest();
        Database.executeBatch(new PayForceMappingUpdateSweepBatch());
        Test.stopTest();

        Assert.areEqual(480, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'Already applied - the sweep must not touch it again.');
    }

    @IsTest
    static void sweepsUpARefundTheSynchronousPathMissed() {
        Account target = new Account(Name = 'Sweep Refund Account', AnnualRevenue = 2000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        // No mapping enabled yet, so neither the capture nor the refund below could apply
        // synchronously - both are left for the sweep to find. Total_Refunded__c is a roll-up of
        // Refund__c, not directly assignable - see PayForceMappingUpdateHandlerTest's own note.
        Payment__c payment = unSweptCapturedPayment(merchant, gateway, target.Id, 300);
        insert new Refund__c(Payment__c = payment.Id, Refund_Amount__c = 300, Status__c = 'Processed');
        Assert.areEqual(2000, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'Sanity check: nothing changed yet - the mapping was not enabled.');

        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);

        Test.startTest();
        Database.executeBatch(new PayForceMappingUpdateSweepBatch());
        Test.stopTest();

        Assert.areEqual(2000, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'The sweep applied both the missed capture (-300) and the missed refund (+300) together.');
        Payment__c after = [SELECT Mapping_Applied__c, Mapping_Refund_Applied__c FROM Payment__c WHERE Id = :payment.Id];
        Assert.isTrue(after.Mapping_Applied__c);
        Assert.areEqual(300, after.Mapping_Refund_Applied__c);
    }
}
