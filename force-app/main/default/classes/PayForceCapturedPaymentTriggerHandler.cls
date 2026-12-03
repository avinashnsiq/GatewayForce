/**
 * PayForceCapturedPaymentTriggerHandler
 * ======================================
 * Detects a Payment__c actually becoming Captured - on insert already Captured, or on update
 * transitioning into it - and, in the very same transaction as the capture: publishes
 * PayForce_Receipt_Email__e so the payer gets a receipt, and reduces whatever record's amount field
 * this payment is mapped against (PayForceMappingUpdateHandler). On update it also detects
 * Total_Refunded__c increasing, and adds that amount back the same way.
 *
 * WHY A TRIGGER RATHER THAN CALLING SOMETHING FROM EACH OF THE SEVEN PLACES A PAYMENT IS CAPTURED
 *   PayForceCashPaymentService, PayForceCheckoutController, PayForceCheckoutControllerGuest,
 *   PayForceEmiAutoChargeService, PayForceRecurringWebhookEventHandler, PayForceWebhookEventHandler and
 *   PayForceTransactionController each set Payment__c.Status__c to Captured their own way. A trigger
 *   on Payment__c itself is the one place every one of those paths already passes through, so this
 *   feature - and the receipt email beside it - needed zero changes to any of them. The same
 *   reasoning covers refunds - however many places touch Total_Refunded__c, this trigger already
 *   sees every one of them.
 *
 * THE RECEIPT EMAIL IS ALWAYS PUBLISHED, NEVER SENT DIRECTLY HERE
 *   Unlike the mapping update below, this is not "try directly, fall back to a platform event only if
 *   it throws." Sending the receipt means reading Payment_Link__c/Payment_Request__c or
 *   Recurring_Payment__c to find the payer's address, and a blocked SELECT does not throw the way a
 *   blocked DML does - it just returns fewer rows - so there is no exception for a try-then-fall-back
 *   pattern to catch. A first version tried exactly that (query directly here, in a `with sharing`
 *   service) and passed every internally-run test while silently sending nothing for a real
 *   Guest-originated payment - confirmed directly against this org: the same query returned the row
 *   immediately as the Community test user and zero rows as the real Site Guest User. Publishing
 *   PayForce_Receipt_Email__e unconditionally and doing the read only in PayForceReceiptEmailHandler's
 *   own Automated Process subscriber context is what makes the read reliable regardless of which of
 *   the seven capture paths raised the payment.
 *
 * SYNCHRONOUS FIRST, PayForce_Mapping_Update__e ONLY AS A FALLBACK - AND ONLY FOR CAPTURES
 *   Plain DML in Apex is not FLS/CRUD-checked, so PayForceMappingUpdateHandler.applyNow can update an
 *   admin-chosen object like Contact immediately, in the same transaction, for every capture path that
 *   runs as a real, licensed user - which in practice is all of them except a Guest User checkout.
 *   A Guest User's object permissions ARE enforced even on plain DML (the same constraint
 *   PayForceSettlementTrigger already exists to work around), so applyNow throws for that one case,
 *   and only then is the work handed off to PayForce_Mapping_Update__e, whose trigger runs as the
 *   Automated Process user instead. Refunds never originate from a Guest or Community payer - only
 *   staff raise one - so applyRefundsNow needs no such fallback; a failure there is left to
 *   PayForceMappingUpdateSweepBatch, the same backstop the capture side also has.
 *
 * WHY Payer_Account__c IS ALSO STAMPED HERE, AND NOT JUST ON CAPTURE
 *   Payment__c has no Account/Contact of its own, so nothing shares an individual payment to the
 *   Community licence that paid it - unlike Guest checkouts, a real portal login cannot be reached
 *   by CspTrustedSite/guest sharing rules at all, and a CspLitePortal (high-volume Community) user
 *   cannot be granted access through Apex Managed Sharing or a Public Group either: both throw
 *   "invalid user or group" for that licence type, confirmed live. Payer_Account__c, copied from
 *   Payment_Link__r.Payer_Account__c the moment a payment is linked, is what lets the org's existing
 *   "Customer Community User" Sharing Set (already matching the same field on Payment_Link__c and
 *   Payment_Request__c) reach Payment__c too. It runs unconditionally, not only on capture, because
 *   PayForceMyPaymentsController.getMyPayments shows every status, not only Captured.
 */
public without sharing class PayForceCapturedPaymentTriggerHandler {
    private static final String STATUS_CAPTURED = 'Captured';

    public static void afterInsert(List<Payment__c> newPayments) {
        stampPayerAccount(newPayments);
        processNewlyCaptured(newPayments, null);
    }

    public static void afterUpdate(List<Payment__c> newPayments, Map<Id, Payment__c> oldById) {
        stampPayerAccount(newPayments);
        processNewlyCaptured(newPayments, oldById);
        processNewRefunds(newPayments, oldById);
    }

    /**
     * Copies Payment_Link__r.Payer_Account__c onto any payment that has a link but no account yet.
     *
     * WRAPPED, UNLIKE EVERYTHING ELSE HERE HAVING ITS OWN GOOD REASON NOT TO BE
     *   This is a display/sharing convenience, not something any payment's own recording can be
     *   allowed to depend on - and it very nearly took every Guest checkout's Payment__c insert down
     *   with it. A real Site Guest User is held to field-level security on reads in a way this
     *   trigger's own `without sharing` and plain-DML assumptions do not cover (the same class of
     *   restriction already documented elsewhere in this org for Guest writes), and the Guest Profile
     *   had never needed - so never carried - read access to Payment_Link__c.Payer_Account__c before
     *   this method started querying it. An uncaught exception here is an uncaught exception in a
     *   trigger, which rolls back the entire Payment__c DML it was attached to - confirmed live: every
     *   one-time Guest checkout payment since this method was introduced left no Payment__c row at
     *   all, not even Authorized, while Payment_Request__c stayed at Sent and Stripe had already
     *   captured the real charge. Granting the missing field permission closes the specific hole
     *   found; this try/catch is what stops the next unforeseen one from ever doing the same again.
     */
    private static void stampPayerAccount(List<Payment__c> newPayments) {
        try {
            Set<Id> linkIds = new Set<Id>();
            for (Payment__c payment : newPayments) {
                if (payment.Payment_Link__c != null && payment.Payer_Account__c == null) {
                    linkIds.add(payment.Payment_Link__c);
                }
            }
            if (linkIds.isEmpty()) {
                return;
            }

            Map<Id, Id> accountByLinkId = new Map<Id, Id>();
            for (Payment_Link__c link : [
                SELECT Id, Payer_Account__c FROM Payment_Link__c WHERE Id IN :linkIds AND Payer_Account__c != null
            ]) {
                accountByLinkId.put(link.Id, link.Payer_Account__c);
            }
            if (accountByLinkId.isEmpty()) {
                return;
            }

            List<Payment__c> updates = new List<Payment__c>();
            for (Payment__c payment : newPayments) {
                Id accountId = (payment.Payment_Link__c == null) ? null : accountByLinkId.get(payment.Payment_Link__c);
                if (accountId != null && payment.Payer_Account__c == null) {
                    updates.add(new Payment__c(Id = payment.Id, Payer_Account__c = accountId));
                }
            }
            if (!updates.isEmpty()) {
                update updates;
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR,
                'PayForceCapturedPaymentTriggerHandler could not stamp Payer_Account__c - a Community ' +
                    'payer may not see this payment in My Payments, but the payment itself must still ' +
                    'record: ' + e.getTypeName() + ': ' + e.getMessage());
        }
    }

    private static void processNewRefunds(List<Payment__c> newPayments, Map<Id, Payment__c> oldById) {
        Set<Id> newlyRefundedIds = new Set<Id>();
        for (Payment__c payment : newPayments) {
            Payment__c before = (oldById == null) ? null : oldById.get(payment.Id);
            if (before == null) {
                continue;
            }
            Decimal refundedBefore = before.Total_Refunded__c == null ? 0 : before.Total_Refunded__c;
            Decimal refundedNow = payment.Total_Refunded__c == null ? 0 : payment.Total_Refunded__c;
            if (refundedNow > refundedBefore) {
                newlyRefundedIds.add(payment.Id);
            }
        }
        if (newlyRefundedIds.isEmpty()) {
            return;
        }

        try {
            PayForceMappingUpdateHandler.applyRefundsNow(newlyRefundedIds);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR,
                'PayForceCapturedPaymentTriggerHandler could not apply a refund reversal for ' +
                    newlyRefundedIds + ' - PayForceMappingUpdateSweepBatch will catch it: ' +
                    e.getTypeName() + ': ' + e.getMessage());
        }
    }

    private static void processNewlyCaptured(List<Payment__c> newPayments, Map<Id, Payment__c> oldById) {
        Set<Id> justCapturedIds = new Set<Id>();
        for (Payment__c payment : newPayments) {
            if (payment.Status__c != STATUS_CAPTURED) {
                continue;
            }
            Payment__c before = (oldById == null) ? null : oldById.get(payment.Id);
            Boolean justCaptured = (before == null) || before.Status__c != STATUS_CAPTURED;
            if (justCaptured) {
                justCapturedIds.add(payment.Id);
            }
        }
        if (justCapturedIds.isEmpty()) {
            return;
        }

        List<PayForce_Receipt_Email__e> receiptEvents = new List<PayForce_Receipt_Email__e>();
        for (Id paymentId : justCapturedIds) {
            receiptEvents.add(new PayForce_Receipt_Email__e(Payment_Id__c = paymentId));
        }
        for (Database.SaveResult result : EventBus.publish(receiptEvents)) {
            if (!result.isSuccess()) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceCapturedPaymentTriggerHandler could not publish PayForce_Receipt_Email__e: ' +
                        result.getErrors()[0].getMessage());
            }
        }

        try {
            PayForceMappingUpdateHandler.applyNow(justCapturedIds);
        } catch (Exception e) {
            // Almost certainly a Guest User checkout, whose licence refuses Edit on whatever object
            // an admin has mapped a payment amount onto - hand the write to the Automated Process
            // user instead, exactly as PayForceSettlementTrigger already does for the same reason.
            List<PayForce_Mapping_Update__e> events = new List<PayForce_Mapping_Update__e>();
            for (Id paymentId : justCapturedIds) {
                events.add(new PayForce_Mapping_Update__e(Payment_Id__c = paymentId));
            }
            for (Database.SaveResult result : EventBus.publish(events)) {
                if (!result.isSuccess()) {
                    System.debug(LoggingLevel.ERROR,
                        'PayForceCapturedPaymentTriggerHandler could not publish PayForce_Mapping_Update__e: ' +
                            result.getErrors()[0].getMessage());
                }
            }
        }
    }
}
