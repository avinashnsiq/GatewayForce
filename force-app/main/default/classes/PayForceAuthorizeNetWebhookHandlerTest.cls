/**
 * PayForceAuthorizeNetWebhookHandlerTest
 * --------------------------------------
 * Covers what a verified Authorize.Net event does to a Payment__c: the status mapping, the hand-off
 * through PayForce_Webhook__e, and - end to end through PayForceWebhookEventHandler, the Automated
 * Process subscriber - that a Pending bank debit becomes Captured WITHOUT spending its link a second
 * time, while a Stripe payment making the same move still does spend it.
 *
 * Events are delivered with Test.getEventBus().deliver(), so the subscriber's own trigger runs.
 */
@isTest
private class PayForceAuthorizeNetWebhookHandlerTest {

    private static final String TRANSACTION_ID = '80060000888';

    /** The event exactly as the router hands it to a handler: parsed from the rebuilt, verified body. */
    private static PayForceWebhookEvent verifiedEvent(String merchantId, String transactionId, String status) {
        Webhook_Gateway__mdt gateway = new Webhook_Gateway__mdt(
            Gateway_Key__c = 'authorizenet',
            Event_Id_Path__c = 'notificationId',
            Event_Type_Path__c = 'eventType',
            Data_Path__c = 'transaction',
            Merchant_Path__c = 'merchantId'
        );
        String body = JSON.serialize(new Map<String, Object>{
            'notificationId' => 'note-1',
            'eventType' => 'net.authorize.payment.authcapture.created',
            'merchantId' => merchantId,
            'transaction' => new Map<String, Object>{
                'transId' => transactionId,
                'transactionStatus' => status
            }
        });
        return PayForceWebhookEvent.parse('authorizenet', body, gateway);
    }

    /** A Pending payment on the given gateway, with a link that has already been used once (as ACH does at submission). */
    private static Payment__c pendingPaymentOn(String gatewayName, Integer linkUseCount, String token) {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, gatewayName);
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 5.00);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'anet_link_' + token);
        link.Use_Count__c = linkUseCount;
        update link;

        Payment__c payment = PayForceTestDataFactory.payment(merchant, gateway, 5.00, 'Pending');
        payment.Gateway_Transaction_Token__c = token;
        payment.Payment_Link__c = link.Id;
        payment.Payment_Method_Type__c = 'ACH';
        update payment;
        return payment;
    }

    private static Payment__c reload(Id paymentId) {
        return [SELECT Id, Status__c, Merchant__c, Payment_Link__c FROM Payment__c WHERE Id = :paymentId];
    }

    private static Integer useCount(Id linkId) {
        return [SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :linkId].Use_Count__c.intValue();
    }

    // ---------------------------------------------------------------- the mapping

    @isTest
    static void capturedIsAuthorizeNetsWordForTakenAndMapsToCaptured() {
        Assert.areEqual('Captured', PayForceAuthorizeNetWebhookHandler.paymentStatusFor('capturedPendingSettlement'),
            'What a card is the moment it is captured, and what an eCheck is once submitted.');
        Assert.areEqual('Captured', PayForceAuthorizeNetWebhookHandler.paymentStatusFor('settledSuccessfully'), 'Settled.');
    }

    @isTest
    static void everyEndedUnsuccessfullyStatusMapsToFailed() {
        for (String status : new List<String>{
            'declined', 'failedReview', 'returnedItem', 'generalError', 'communicationError', 'settlementError', 'expired'
        }) {
            Assert.areEqual('Failed', PayForceAuthorizeNetWebhookHandler.paymentStatusFor(status), status);
        }
        Assert.areEqual('Voided', PayForceAuthorizeNetWebhookHandler.paymentStatusFor('voided'), 'Voided.');
        Assert.areEqual('Disputed', PayForceAuthorizeNetWebhookHandler.paymentStatusFor('chargeback'), 'Disputed.');
    }

    @isTest
    static void anythingUnfinishedOrUnfamiliarIsLeftAlone() {
        for (String status : new List<String>{
            'authorizedPendingCapture', 'underReview', 'FDSPendingReview', 'FDSAuthorizedPendingReview',
            'pendingFinalSettlement', 'approvedReview', 'updatingSettlement', 'refundSettledSuccessfully',
            'someStatusInvented', '', null
        }) {
            Assert.isNull(PayForceAuthorizeNetWebhookHandler.paymentStatusFor(status),
                'A status this app has no answer for must not be forced into one: ' + status);
        }
    }

    // ---------------------------------------------------------------- publishing

    @isTest
    static void aStatusThatChangesNothingPublishesNothing() {
        Payment__c payment = pendingPaymentOn('Authorize.Net', 1, TRANSACTION_ID);

        Test.startTest();
        String note = new PayForceAuthorizeNetWebhookHandler().handle(
            verifiedEvent(String.valueOf(payment.Merchant__c), TRANSACTION_ID, 'FDSPendingReview'), null
        );
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.isTrue(note.contains('no change'), 'It says so.');
        Assert.areEqual('Pending', reload(payment.Id).Status__c, 'The payment is untouched.');
    }

    @isTest
    static void aVerifiedCapturePromotesAPendingBankDebitWithoutSpendingItsLinkAgain() {
        Payment__c payment = pendingPaymentOn('Authorize.Net', 1, TRANSACTION_ID);

        Test.startTest();
        String note = new PayForceAuthorizeNetWebhookHandler().handle(
            verifiedEvent(String.valueOf(payment.Merchant__c), TRANSACTION_ID, 'capturedPendingSettlement'), null
        );
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.isTrue(note.contains('Queued Captured'), 'It queued the promotion.');
        Assert.areEqual('Captured', reload(payment.Id).Status__c, 'Pending becomes Captured.');
        Assert.areEqual(1, useCount(payment.Payment_Link__c),
            'The link was spent when the debit was accepted; promoting it must not count the payment twice.');

        List<Webhook_Event__c> ledger = [
            SELECT Event_Type__c, Processing_Status__c, External_Event_Id__c, Payment__c
            FROM Webhook_Event__c
        ];
        Assert.areEqual(1, ledger.size(), 'One ledger row.');
        Assert.areEqual('authorizenet:' + TRANSACTION_ID + ':capturedPendingSettlement', ledger[0].External_Event_Id__c,
            'Keyed on the transaction and its status.');
        Assert.areEqual(payment.Id, ledger[0].Payment__c, 'Tied to the payment it moved.');
    }

    @isTest
    static void aStripePaymentMakingTheSameMoveStillSpendsItsLink() {
        // The counterpart that proves the Authorize.Net exemption is a decision and not an accident:
        // a Stripe payment is Pending because nothing has happened, so its link is still live.
        Payment__c payment = pendingPaymentOn('Stripe', 0, 'pi_test_' + TRANSACTION_ID);

        Test.startTest();
        EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = String.valueOf(payment.Merchant__c),
            Event_Id__c = 'evt_test_1',
            Event_Type__c = 'payment.captured',
            Intent_Id__c = 'pi_test_' + TRANSACTION_ID,
            Payment_Status__c = 'Captured',
            Payload__c = '{}'
        ));
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.areEqual('Captured', reload(payment.Id).Status__c, 'Captured.');
        Assert.areEqual(1, useCount(payment.Payment_Link__c), 'Stripe\'s Pending -> Captured still spends the link.');
    }

    @isTest
    static void theSameStatusForTheSameTransactionIsAppliedOnce() {
        Payment__c payment = pendingPaymentOn('Authorize.Net', 1, TRANSACTION_ID);
        PayForceWebhookEvent event = verifiedEvent(String.valueOf(payment.Merchant__c), TRANSACTION_ID, 'capturedPendingSettlement');

        Test.startTest();
        new PayForceAuthorizeNetWebhookHandler().handle(event, null);
        new PayForceAuthorizeNetWebhookHandler().handle(event, null);
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c], 'A repeated announcement is one ledger row.');
        Assert.areEqual('Captured', reload(payment.Id).Status__c, 'And one promotion.');
    }

    @isTest
    static void aFailureReportedForAPendingDebitMovesItToFailed() {
        Payment__c payment = pendingPaymentOn('Authorize.Net', 1, TRANSACTION_ID);

        Test.startTest();
        new PayForceAuthorizeNetWebhookHandler().handle(
            verifiedEvent(String.valueOf(payment.Merchant__c), TRANSACTION_ID, 'returnedItem'), null
        );
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.areEqual('Failed', reload(payment.Id).Status__c, 'A returned debit is not a captured one.');
    }

    @isTest
    static void aPaymentBelongingToAnotherMerchantIsNeverMoved() {
        Payment__c payment = pendingPaymentOn('Authorize.Net', 1, TRANSACTION_ID);
        Merchant__c someoneElse = PayForceTestDataFactory.merchant();

        Test.startTest();
        new PayForceAuthorizeNetWebhookHandler().handle(
            verifiedEvent(String.valueOf(someoneElse.Id), TRANSACTION_ID, 'capturedPendingSettlement'), null
        );
        Test.getEventBus().deliver();
        Test.stopTest();

        Assert.areEqual('Pending', reload(payment.Id).Status__c,
            'The payment is matched on merchant AND transaction id: one merchant\'s event cannot move another\'s payment.');
    }

    // ---------------------------------------------------------------- refusals

    @isTest
    static void anEventWithNoTransactionIdFails() {
        String message = null;
        try {
            new PayForceAuthorizeNetWebhookHandler().handle(verifiedEvent('001000000000001', null, 'capturedPendingSettlement'), null);
        } catch (PayForceAuthorizeNetWebhookHandler.AuthorizeNetWebhookException e) {
            message = e.getMessage();
        }
        Assert.isNotNull(message, 'It cannot act on nothing.');
    }

    @isTest
    static void anEventThatNamesNoMerchantFailsRatherThanGuessing() {
        String message = null;
        try {
            new PayForceAuthorizeNetWebhookHandler().handle(verifiedEvent(null, TRANSACTION_ID, 'capturedPendingSettlement'), null);
        } catch (PayForceAuthorizeNetWebhookHandler.AuthorizeNetWebhookException e) {
            message = e.getMessage();
        }
        Assert.isNotNull(message, 'With no merchant no payment can be matched, and it must not pick one.');
    }
}
