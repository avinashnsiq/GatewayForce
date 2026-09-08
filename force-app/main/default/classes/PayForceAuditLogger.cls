/**
 * PayForceAuditLogger
 * -------------------
 * Writes one immutable Audit_Log__c row describing who did what, to which record, and when.
 *
 * Field mapping (API names read from objects/Audit_Log__c/fields/):
 *   Event_Type__c      <- eventType         restricted picklist
 *   Affected_Record__c <- affectedRecordId  Text(18)
 *   Affected_Object__c <- objectApiName     Text(100)
 *   Detail__c          <- detail            LongTextArea(32768)
 *   Timestamp__c       <- System.now()
 *   Actor_User__c      <- UserInfo.getUserId()
 *
 * Event_Type__c must be one of: Create, Update, Delete, Login, Gateway Config Change,
 * Credential Rotation, Refund Approval, Payment Processed, Webhook Received, Other.
 * The picklist is restricted at the field level, so an unrecognised value is rejected by the
 * platform rather than silently rewritten. A blank value is normalised to Other.
 *
 * NEVER THROWS. Auditing must not be able to break the business transaction that triggered it,
 * so every failure is caught and written to the debug log instead of surfacing.
 *
 * SECURITY: the detail argument is stored verbatim. Callers must never pass a card number,
 * a CVV, a CVC, a gateway secret, an API key or any bearer token into it. Only opaque
 * gateway tokens and non-sensitive descriptions belong in an audit trail.
 *
 * BULK: each call performs one DML statement. Never call log() from inside a loop - build the
 * work outside the loop, or use logAsync() once per transaction boundary.
 */
public with sharing class PayForceAuditLogger {
    private static final String EVENT_TYPE_OTHER = 'Other';

    /** Deployed field lengths on Audit_Log__c. Values longer than these are trimmed, not dropped. */
    private static final Integer OBJECT_API_NAME_MAX_LENGTH = 100;
    private static final Integer DETAIL_MAX_LENGTH = 32768;

    /**
     * Writes an audit row synchronously, in the calling transaction.
     * Swallows every failure - a broken audit write never breaks the caller.
     */
    public static void log(String eventType, Id affectedRecordId, String objectApiName, String detail) {
        try {
            insert buildEntry(eventType, affectedRecordId, objectApiName, detail);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceAuditLogger.log could not write an audit entry for event type "' +
                    eventType +
                    '" on ' +
                    objectApiName +
                    ' ' +
                    affectedRecordId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
        }
    }

    /**
     * Writes an audit row in a separate transaction, so a rollback of the caller's work does not
     * take the audit trail with it, and so the caller keeps its own DML limits.
     *
     * Delegates to a private @future(callout=false) method. When the caller is already running
     * asynchronously a future cannot be enqueued from there, so the write falls back to the
     * synchronous path rather than being lost.
     */
    public static void logAsync(String eventType, Id affectedRecordId, String objectApiName, String detail) {
        try {
            if (System.isFuture() || System.isBatch()) {
                log(eventType, affectedRecordId, objectApiName, detail);
            } else {
                logFuture(eventType, affectedRecordId, objectApiName, detail);
            }
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceAuditLogger.logAsync could not enqueue an audit entry for event type "' +
                    eventType +
                    '" - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
        }
    }

    /** Asynchronous worker. callout=false: auditing never talks to a gateway. */
    @future(callout=false)
    private static void logFuture(String eventType, Id affectedRecordId, String objectApiName, String detail) {
        log(eventType, affectedRecordId, objectApiName, detail);
    }

    /** Builds the in-memory row. No DML, no SOQL, so it is safe to reuse from anywhere. */
    private static Audit_Log__c buildEntry(String eventType, Id affectedRecordId, String objectApiName, String detail) {
        return new Audit_Log__c(
            Event_Type__c = String.isBlank(eventType) ? EVENT_TYPE_OTHER : eventType.trim(),
            Affected_Record__c = (affectedRecordId == null) ? null : String.valueOf(affectedRecordId),
            Affected_Object__c = truncate(objectApiName, OBJECT_API_NAME_MAX_LENGTH),
            Detail__c = truncate(detail, DETAIL_MAX_LENGTH),
            Timestamp__c = System.now(),
            Actor_User__c = UserInfo.getUserId()
        );
    }

    /** Trims to the deployed field length so an oversize argument degrades instead of failing. */
    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return null;
        }
        return (value.length() > maxLength) ? value.substring(0, maxLength) : value;
    }
}