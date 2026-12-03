/**
 * PayForceReceiptPdfControllerGuest
 * ------------------------------
 * Backs PayForceReceiptPdf.page. Reads every value it shows straight off the URL parameters
 * PayForceReceiptEmailHandler sets on the PageReference before calling getContentAsPDF() - see that
 * page's own header on why this never queries Payment__c itself.
 *
 * getReceiptPdfBase64 IS THE SAME RENDER, CALLABLE FROM AN LWC
 *   payforceReceipt's own Print/download action wants the identical PDF the email attachment would
 *   have been - not a re-derivation of it - so this builds the exact same PageReference with the
 *   exact same seven parameters and calls the exact same getContentAsPDF(). It differs from the
 *   email path in the one way that matters: it runs synchronously, as whichever real user (Guest,
 *   Community payer, or internal staff) clicked Print, in the same request their browser is already
 *   waiting on - never inside a trigger, and never as the Automated Process user. Both of those are
 *   documented elsewhere as hard walls for this exact call (PayForceReceiptEmailHandler's own
 *   header: getContentAsPDF() refuses to run inside a trigger at all, and the Automated Process user
 *   it otherwise runs as there gets "insufficient privileges to access the controller" - a failure
 *   Salesforce does not even let Apex catch). A real user's own request is neither of those contexts,
 *   so this is expected to succeed where that one could not - but it has not been proven against
 *   every audience yet, which is why the caller still falls back to a plain HTML download rather
 *   than trusting this unconditionally.
 *
 * WHY THERE IS NO TEST FOR THIS METHOD
 *   getContentAsPDF() cannot be exercised from a test context at all - confirmed directly against
 *   this org: "System.VisualforceException: Methods defined as TestMethod do not support getContent
 *   call", thrown unconditionally, the same platform wall PayForceReceiptEmailHandler's own header
 *   already documents for calling it from a trigger. There is no stub or mock for it either, so the
 *   one line that matters here has no automated coverage; the try/catch around it, and the fallback
 *   in payforceReceipt.js that depends on it throwing cleanly, are what a live test actually verifies
 *   instead.
 */
public without sharing class PayForceReceiptPdfControllerGuest {

    /**
     * @param merchantAddress, merchantEmail, paymentRequestName, payerName
     *        the same letterhead/Summary/Recipient facts printableMarkup already puts on the
     *        on-screen receipt - optional, so PayForceReceiptEmailHandler's own (currently disabled)
     *        call to this same page, which does not pass them, still renders exactly as before: each
     *        one's absence just omits that section, the same way printableMarkup already treats them.
     *        No merchantLogoUrl parameter here - see merchantLogoUrl's own field comment below on why.
     * @return base64-encoded PDF bytes for the exact same receipt PayForceReceiptPdf.page renders.
     */
    @AuraEnabled
    public static String getReceiptPdfBase64(
        String merchant, String ref, String amountText, String dateText, String methodText,
        String txn, String status, String merchantAddress, String merchantEmail,
        String paymentRequestName, String payerName
    ) {
        try {
            PageReference pdfPage = Page.PayForceReceiptPdf;
            pdfPage.getParameters().put('merchant', merchant);
            pdfPage.getParameters().put('ref', ref);
            pdfPage.getParameters().put('amount', amountText);
            pdfPage.getParameters().put('date', dateText);
            pdfPage.getParameters().put('method', methodText);
            pdfPage.getParameters().put('txn', txn);
            pdfPage.getParameters().put('status', status);
            pdfPage.getParameters().put('address', merchantAddress);
            pdfPage.getParameters().put('email', merchantEmail);
            pdfPage.getParameters().put('paymentRequest', paymentRequestName);
            pdfPage.getParameters().put('payer', payerName);
            return EncodingUtil.base64Encode(pdfPage.getContentAsPDF());
        } catch (Exception e) {
            // AuraHandledException.getMessage() ignores whatever the constructor was given unless
            // setMessage() is called afterwards - a long-standing Apex quirk that would otherwise
            // mask the real reason behind a generic "Script-thrown exception" on the client.
            AuraHandledException wrapped = new AuraHandledException(
                'Could not render a PDF receipt: ' + e.getTypeName() + ': ' + e.getMessage()
            );
            wrapped.setMessage('Could not render a PDF receipt: ' + e.getTypeName() + ': ' + e.getMessage());
            throw wrapped;
        }
    }
    public String merchantName { get; private set; }
    public String reference { get; private set; }
    public String amountText { get; private set; }
    public String dateText { get; private set; }
    public String methodText { get; private set; }
    public String transactionId { get; private set; }
    public String statusText { get; private set; }
    public Boolean isFailed { get; private set; }

    /*
     * The extra letterhead/Summary/Recipient facts - blank, not EMPTY_VALUE, when the caller has none
     * to give: unlike the seven facts above (always shown, so a missing one reads as "â€”"), these are
     * each a whole section that must disappear entirely rather than show a placeholder, the same way
     * printableMarkup's own addressHtml/emailHtml/paymentRequestTable/recipientSection do on screen.
     */
    public String merchantAddress { get; private set; }
    public String merchantEmail { get; private set; }
    public String paymentRequestName { get; private set; }
    public String payerName { get; private set; }

    /*
     * NO merchantLogoUrl HERE, ON PURPOSE - removed, not just unrendered
     *   PayForceReceiptPdf.page tried an <apex:image> for the merchant logo and pulled it back out
     *   after a live Guest checkout print crashed with an uncaught, uncatchable platform error.
     *   Chasing that down further (by capturing the actual live request body) found the real reason:
     *   this org's merchant logo is not hosted at a URL at all - merchantLogoUrl is a full data: URI,
     *   tens of thousands of base64 characters, embedded inline. Sending that as one request
     *   parameter is what broke the call before Apex ever ran; nothing in this class's own try/catch
     *   could ever have reached it. The parameter is gone from getReceiptPdfBase64 entirely rather
     *   than left unused, so nothing can send it again.
     */

    private static final String EMPTY_VALUE = 'â€”';

    public PayForceReceiptPdfControllerGuest() {
        Map<String, String> params = ApexPages.currentPage().getParameters();
        merchantName = valueOf(params, 'merchant');
        reference = valueOf(params, 'ref');
        amountText = valueOf(params, 'amount');
        dateText = valueOf(params, 'date');
        methodText = valueOf(params, 'method');
        transactionId = valueOf(params, 'txn');
        statusText = valueOf(params, 'status');
        isFailed = 'Failed'.equalsIgnoreCase(params.get('status'));
        merchantAddress = params.get('address');
        merchantEmail = params.get('email');
        paymentRequestName = params.get('paymentRequest');
        payerName = params.get('payer');
    }

    public String getHeadline() {
        return isFailed ? 'Payment Failed' : 'Payment Successful';
    }

    public Boolean getHasAddress() {
        return String.isNotBlank(merchantAddress);
    }

    public Boolean getHasEmail() {
        return String.isNotBlank(merchantEmail);
    }

    public Boolean getHasPaymentRequest() {
        return String.isNotBlank(paymentRequestName);
    }

    public Boolean getHasPayer() {
        return String.isNotBlank(payerName);
    }

    private static String valueOf(Map<String, String> params, String key) {
        String value = params.get(key);
        return String.isBlank(value) ? EMPTY_VALUE : value;
    }
}
