/**
 * Tests for PayForceCapturedPaymentTriggerHandler's Payer_Account__c stamping - see its own header
 * on why this exists: a CspLitePortal (high-volume Community) payer cannot be granted access to a
 * Payment__c any other way, so this is what lets the org's existing "Customer Community User"
 * Sharing Set reach it. The mapping-decrement and refund-reversal side of this same trigger is
 * covered by PayForceMappingUpdateHandlerTest and PayForceMappingUpdateSweepBatchTest instead.
 */
@IsTest
private class PayForcePayerAccountStampTest {

    @IsTest
    static void aPaymentLinkedToAnAccountIsStampedWithThatAccountOnInsert() {
        Account payerAccount = PayForceTestDataFactory.payerAccount('stamp.test@gatewayforce.test.invalid');

        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 40);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'pf_stamp_test_' + request.Id);
        update new Payment_Link__c(Id = link.Id, Payer_Account__c = payerAccount.Id);

        Test.startTest();
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Payment_Link__c = link.Id,
            Amount__c = 40,
            Currency__c = 'USD',
            Status__c = 'Authorized',
            Capture_Type__c = 'Manual',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_stamp_test'
        );
        insert payment;
        Test.stopTest();

        Assert.areEqual(payerAccount.Id, [SELECT Payer_Account__c FROM Payment__c WHERE Id = :payment.Id].Payer_Account__c,
            'Copied from the link so the Customer Community Sharing Set can reach this payment - not gated on capture, since My Payments shows every status.');
    }

    @IsTest
    static void aPaymentWithNoLinkIsLeftWithNoAccount() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        Test.startTest();
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Amount__c = 10,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Cash',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_no_link_test'
        );
        insert payment;
        Test.stopTest();

        Assert.isNull([SELECT Payer_Account__c FROM Payment__c WHERE Id = :payment.Id].Payer_Account__c,
            'Nothing to copy - a Cash/Guest payment with no Payment_Link__c has no account to stamp.');
    }

    @IsTest
    static void aLinkWithNoPayerAccountLeavesThePaymentUnstamped() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 15);
        // A Guest link - never gets a Payer_Account__c, since only a Community recipient does.
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'pf_stamp_guest_test_' + request.Id);

        Test.startTest();
        Payment__c payment = new Payment__c(
            Merchant__c = merchant.Id,
            Gateway_Connection__c = gateway.Id,
            Payment_Link__c = link.Id,
            Amount__c = 15,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_guest_link_test'
        );
        insert payment;
        Test.stopTest();

        Assert.isNull([SELECT Payer_Account__c FROM Payment__c WHERE Id = :payment.Id].Payer_Account__c,
            'The link itself carries no account - a Guest link never does - so there is nothing to copy.');
    }
}
