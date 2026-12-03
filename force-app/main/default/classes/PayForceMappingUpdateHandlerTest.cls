/**
 * Tests for PayForceCapturedPaymentTrigger -> PayForceMappingUpdateHandler.applyNow, the synchronous
 * path that reduces a mapped record's amount field by whatever a payment just captured. The
 * PayForce_Mapping_Update__e fallback and PayForceMappingUpdateSweepBatch backstop are covered in
 * PayForceMappingUpdateSweepBatchTest - see PayForceMappingUpdateHandler's own header for why both
 * exist alongside this synchronous path.
 *
 * Exercised end to end through real Payment__c DML rather than by calling the handler classes
 * directly, since the trigger wiring itself - detecting the Captured transition - is as much a part
 * of this feature as the arithmetic. Uses Account.AnnualRevenue as the mapped field, the same
 * "real standard field, no custom fixture needed" convention PayForceObjectMappingServiceTest
 * already uses.
 */
@IsTest
private class PayForceMappingUpdateHandlerTest {

    private static Payment__c capturedPaymentAgainst(
        Merchant__c merchant, Gateway_Connection__c gateway, Decimal amount, Id relatedRecordId
    ) {
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Amount__c = amount,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_mapping_update_' + relatedRecordId,
            Processed_Date__c = System.now(),
            Related_Record_Id__c = relatedRecordId
        );
        insert payment;
        return payment;
    }

    @IsTest
    static void capturingAPaymentReducesTheMappedAmountField() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);

        Account target = new Account(Name = 'Mapping Update Test Account', AnnualRevenue = 20000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        capturedPaymentAgainst(merchant, gateway, 5, target.Id);
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(19995, after.AnnualRevenue, 'The mapped field drops by exactly what was paid.');
    }

    @IsTest
    static void aPaymentWithNoRelatedRecordDoesNothing() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        capturedPaymentAgainst(merchant, gateway, 5, null);
        Test.stopTest();
        // Reaching this line without an exception is the assertion - there is nothing to update.
    }

    @IsTest
    static void anUnmappedObjectTypeIsLeftAlone() {
        Account target = new Account(Name = 'Unmapped Account', AnnualRevenue = 500);
        insert target;
        // Deliberately no PayForceObjectMappingService.saveMapping call for Account.

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        capturedPaymentAgainst(merchant, gateway, 100, target.Id);
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(500, after.AnnualRevenue, 'No mapping exists for Account, so nothing changes.');
    }

    @IsTest
    static void aDisabledMappingIsLeftAlone() {
        PayForceObjectMappingService.SaveResult saved =
            PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        PayForceObjectMappingService.disableMapping(saved.developerName);

        Account target = new Account(Name = 'Disabled Mapping Account', AnnualRevenue = 500);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        capturedPaymentAgainst(merchant, gateway, 100, target.Id);
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(500, after.AnnualRevenue, 'A disabled mapping should not take effect.');
    }

    @IsTest
    static void anAlreadyCapturedPaymentIsNeverDecrementedTwice() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'No Double Decrement Account', AnnualRevenue = 100);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        Payment__c payment = capturedPaymentAgainst(merchant, gateway, 10, target.Id);
        // An unrelated later edit to the same already-Captured payment must not fire a second event.
        update new Payment__c(Id = payment.Id, Gateway_Response_Code__c = 'unrelated_note');
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(90, after.AnnualRevenue, 'Only the original capture should have decremented the field.');
    }

    @IsTest
    static void twoPaymentsAgainstTheSameRecordInOneBatchBothApplyWithoutADuplicateIdError() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Shared Target Account', AnnualRevenue = 1000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        // One insert, two rows, both pointing at the same record - PayForceCapturedPaymentTrigger
        // sees both in the same Trigger.new, which is exactly the shape that once produced
        // "Duplicate id in list" by building two same-id SObjects for one Database.update.
        insert new List<Payment__c>{
            new Payment__c(
                Merchant__c = merchant.Id, Gateway_Connection__c = gateway.Id, Amount__c = 30,
                Currency__c = 'USD', Status__c = 'Captured', Capture_Type__c = 'Auto',
                Payment_Method_Type__c = 'Credit Card', Initiation_Channel__c = 'Portal Checkout',
                Gateway_Transaction_Token__c = 'tok_shared_target_1', Related_Record_Id__c = target.Id
            ),
            new Payment__c(
                Merchant__c = merchant.Id, Gateway_Connection__c = gateway.Id, Amount__c = 70,
                Currency__c = 'USD', Status__c = 'Captured', Capture_Type__c = 'Auto',
                Payment_Method_Type__c = 'Credit Card', Initiation_Channel__c = 'Portal Checkout',
                Gateway_Transaction_Token__c = 'tok_shared_target_2', Related_Record_Id__c = target.Id
            )
        };
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(900, after.AnnualRevenue, 'Both payments against the same record are totalled into one update.');
    }

    @IsTest
    static void anOverpaymentFloorsTheMappedFieldAtZeroRatherThanGoingNegative() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Overpayment Account', AnnualRevenue = 100);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        capturedPaymentAgainst(merchant, gateway, 150, target.Id);
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(0, after.AnnualRevenue,
            'A payment larger than what remained should floor the field at zero, not drive it negative.');
    }

    @IsTest
    static void twoOverpayingPaymentsInOneBatchBothFloorAtZero() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Batched Overpayment Account', AnnualRevenue = 50);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        insert new List<Payment__c>{
            new Payment__c(
                Merchant__c = merchant.Id, Gateway_Connection__c = gateway.Id, Amount__c = 40,
                Currency__c = 'USD', Status__c = 'Captured', Capture_Type__c = 'Auto',
                Payment_Method_Type__c = 'Credit Card', Initiation_Channel__c = 'Portal Checkout',
                Gateway_Transaction_Token__c = 'tok_batched_overpay_1', Related_Record_Id__c = target.Id
            ),
            new Payment__c(
                Merchant__c = merchant.Id, Gateway_Connection__c = gateway.Id, Amount__c = 40,
                Currency__c = 'USD', Status__c = 'Captured', Capture_Type__c = 'Auto',
                Payment_Method_Type__c = 'Credit Card', Initiation_Channel__c = 'Portal Checkout',
                Gateway_Transaction_Token__c = 'tok_batched_overpay_2', Related_Record_Id__c = target.Id
            )
        };
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(0, after.AnnualRevenue,
            '50 - 40 - 40 would be -30 unfloored; floored at each step it lands at zero, not negative.');
    }

    @IsTest
    static void aNonCapturedPaymentPublishesNoEvent() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Authorized Only Account', AnnualRevenue = 500);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Amount__c = 100,
            Currency__c = 'USD',
            Status__c = 'Authorized',
            Capture_Type__c = 'Manual',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_mapping_update_authorized',
            Related_Record_Id__c = target.Id
        );
        insert payment;
        Test.stopTest();

        Account after = [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id];
        Assert.areEqual(500, after.AnnualRevenue, 'An Authorized payment has not actually been paid yet.');
    }

    // ------------------------------------------------------------------ refund reversal
    //
    // Total_Refunded__c is a roll-up summary of Refund__c.Refund_Amount__c filtered to
    // Status__c = 'Processed' (see PayForceRefundController's own header) - it cannot be assigned
    // directly, so these insert the child Refund__c the platform rolls up instead.

    private static void processedRefund(Id paymentId, Decimal amount) {
        insert new Refund__c(Payment__c = paymentId, Refund_Amount__c = amount, Status__c = 'Processed');
    }

    @IsTest
    static void refundingACapturedPaymentAddsBackWhatWasRefunded() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Refund Reversal Account', AnnualRevenue = 20000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        Payment__c payment = capturedPaymentAgainst(merchant, gateway, 100, target.Id);
        Assert.areEqual(19900, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue);

        Test.startTest();
        processedRefund(payment.Id, 100);
        Test.stopTest();

        Assert.areEqual(20000, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'A full refund restores the field to where it was before the capture.');
    }

    @IsTest
    static void aSecondLargerPartialRefundOnlyAddsBackTheNewDifference() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Partial Refund Account', AnnualRevenue = 1000);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        Payment__c payment = capturedPaymentAgainst(merchant, gateway, 200, target.Id);
        Assert.areEqual(800, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue);

        Test.startTest();
        // A 50 partial refund, then a second, separate 70 partial refund - Total_Refunded__c rolls
        // up to 120 total, and only the new 70 difference should be added on the second pass.
        processedRefund(payment.Id, 50);
        processedRefund(payment.Id, 70);
        Test.stopTest();

        Assert.areEqual(920, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            '800 + 50 + 70 = 920, not 800 + 50 + 120.');
    }

    @IsTest
    static void anUnrelatedEditAfterARefundDoesNotAddItBackAgain() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'No Double Refund Account', AnnualRevenue = 300);
        insert target;

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        Payment__c payment = capturedPaymentAgainst(merchant, gateway, 50, target.Id);

        Test.startTest();
        processedRefund(payment.Id, 50);
        update new Payment__c(Id = payment.Id, Gateway_Response_Code__c = 'unrelated_note');
        Test.stopTest();

        Assert.areEqual(300, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'The refund was already added back once - the later unrelated edit must not add it again.');
    }
}
