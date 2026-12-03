import { LightningElement, api } from 'lwc';
import getReceiptPdfBase64 from '@salesforce/apex/PayForceReceiptPdfControllerGuest.getReceiptPdfBase64';

/**
 * payforceReceipt
 * ================
 * The payment receipt overlay, shared by every place a payer or an operator sees the outcome of one
 * payment: the cash console, the Community checkout, the Guest checkout, and the Print action on the
 * Community payer's own transaction list.
 *
 * WHY ONE COMPONENT FOR FOUR CALLERS
 *   Each caller fetches its receipt from a different, audience-scoped Apex method - an internal user
 *   reads PayForceTransactionController.getTransactionDetail, a Community payer reads
 *   PayForceMyPaymentsController.getPaymentDetail, and a Guest payer reads the dedicated
 *   PayForceCheckoutControllerGuest.getReceipt, which deliberately does not reuse either of those
 *   `with sharing` classes - but all three return the same field names for the subset this component
 *   reads (amount, currencyCode, status, methodType, transactionToken, payerName, merchantName,
 *   merchantLogoUrl, name, capturedDate), so the shaping into display-ready text happens exactly once,
 *   here, whichever audience is looking at it.
 *
 * PRINTING
 *   window.print() on the page itself would print the whole host page - the checkout chrome, the
 *   console rail - because a native <dialog>'s top-layer promotion is a paint-order trick, not a
 *   print-time filter, and this component's styles are scoped to its own shadow root and cannot
 *   reach in to hide anything outside it. printNow() instead builds the receipt as a plain,
 *   self-contained HTML string and prints THAT, in isolation, using a hidden same-page <iframe>
 *   rather than window.open(): a new window is a popup by the browser's own definition, and on an
 *   Experience Cloud site that request was repeatedly refused (silently downgraded to a blank
 *   background tab) even when opened synchronously inside the click that triggered it - proven
 *   against the real deployed site, not just guessed at from timing theory. Writing into a hidden
 *   iframe that is already part of THIS page needs no popup permission of any kind, so it has
 *   nothing left to be blocked by.
 *
 *   That iframe trick is still desktop-shaped, though: a hidden, off-screen iframe's print() is
 *   unreliable on phone browsers specifically, which is exactly where every payer actually taps
 *   Print - mobile Chrome/Safari route window.print()-family calls through the OS share/print
 *   sheet, and that sheet frequently never opens at all for content sitting in a background iframe
 *   the visible tab never rendered. So printNow() no longer only tries to print: it also always
 *   downloads a real file, independent of whether the browser's print sheet actually appeared. A
 *   payer always leaves this click with something in hand, even on the one class of device where
 *   the print attempt is the least reliable.
 *
 * DOWNLOADING
 *   downloadPdfThenFallBackToHtml tries a real PDF first - PayForceReceiptPdfControllerGuest.
 *   getReceiptPdfBase64 renders the exact same PayForceReceiptPdf.page the (currently disabled)
 *   receipt email would have attached - and falls back to the same self-contained HTML printNow
 *   prints (downloadReceipt) if that call fails for any reason. Either way the file reaches the
 *   browser through downloadDataUri, a temporary anchor whose href is a data: URI: not Blob +
 *   URL.createObjectURL, which this component tried first and which a live test on the real
 *   deployed Experience Cloud site rejected outright under Content-Security-Policy's connect-src -
 *   see downloadDataUri's own header for why a data: URI does not hit the same wall.
 */
const EMPTY_VALUE = 'â€”';

/** The one Payment__c.Status__c value a receipt ever needs to read as an outright failure. */
const FAILURE_STATUSES = new Set(['Failed']);

export default class PayforceReceipt extends LightningElement {
    /** The raw receipt from Apex - TransactionDetail or GuestReceipt shaped - or null while loading. */
    @api rawReceipt;

    /** True while the parent's Apex call is outstanding. */
    @api loading = false;

    /** A payer-safe message, set by the parent when its Apex call failed. */
    @api error = '';

    /**
     * Shown as a second button beside Print when set, e.g. "Continue to My Payments". Absent for the
     * Guest checkout, which has no signed-in home to send a payer on to.
     */
    @api continueLabel = '';

    /** What document.body.style.overflow was before this dialog locked page scroll. */
    _bodyOverflow = null;

    /** Opens the dialog. Safe to call before rawReceipt arrives - loading/error carry the state. */
    @api
    openDialog() {
        if (typeof document !== 'undefined' && document.body) {
            this._bodyOverflow = document.body.style.overflow;
            document.body.style.overflow = 'hidden';
        }
        const dialog = this.template.querySelector('.pr-dialog');
        if (dialog && typeof dialog.showModal === 'function' && !dialog.open) {
            dialog.showModal();
        }
    }

    /** Closes the dialog. Triggers the same native `close` event a payer's own click would. */
    @api
    closeDialog() {
        const dialog = this.template.querySelector('.pr-dialog');
        if (dialog && dialog.open) {
            dialog.close();
        }
    }

    /**
     * Builds the receipt as a plain, self-contained HTML string and prints it through a hidden
     * same-page iframe - see this file's own PRINTING note above on why not window.open(). Safe to
     * call before data has actually loaded - a no-op until rawReceipt is set, so a caller that fires
     * this eagerly (the Print button on a transaction list, before its own Apex fetch resolves) does
     * nothing until called again once the receipt is actually ready. Timing no longer matters the way
     * it did for window.open(): writing into an iframe already sitting in this page's own DOM needs no
     * popup permission, so calling this from deep inside an async continuation is exactly as safe as
     * calling it synchronously from the click itself.
     */
    @api
    printNow() {
        const data = this.receipt;
        if (!data) {
            return;
        }
        const markup = this.printableMarkup(data);

        /*
         * The download runs first and unconditionally, before the iframe/print attempt below is
         * even reached - not after it. A live test against the real deployed Experience Cloud site
         * showed the print attempt taking the whole click down with it: neither the print sheet nor
         * a download happened, and the open dialog itself closed - consistent with an uncaught
         * exception escaping the click handler (a Community/Guest page runs this component under
         * Lightning Web Security, which membranes DOM access other than the component's own tree,
         * and an iframe's contentWindow/contentDocument is exactly the kind of cross-window reach
         * LWS is built to intercept). A data: URI and a synthetic anchor click need none of that
         * cross-window reach, so it is what payers can actually depend on, and it now runs before
         * anything that might throw gets a chance to cancel it.
         */
        this.downloadPdfThenFallBackToHtml(data, markup);

        // Best-effort only from here down. Any failure - LWS blocking the reach into another
        // window, a browser refusing print() on a hidden frame, anything else - is swallowed so it
        // can never take the download above down with it, and can never reach back out to the
        // dialog either.
        try {
            const iframe = this.printFrame();
            const doc = iframe.contentWindow.document;
            doc.open();
            doc.write(markup);
            doc.close();

            const triggerPrint = () => {
                try {
                    // No focus() call, dropped as a precaution rather than a proven cause: moving
                    // focus into another browsing context while a showModal() dialog owns the
                    // page's own focus trap is a plausible way for a browser to light-dismiss it,
                    // and print() does not actually require the call first.
                    iframe.contentWindow.print();
                } catch (e) {
                    // Nothing left to fall back to at this point - the download already happened.
                }
            };
            // onload does not reliably fire for an iframe filled with document.write in every
            // browser, so the print is also scheduled directly - whichever runs first wins, and the
            // other call is harmless against the same already-printing frame.
            iframe.onload = triggerPrint;
            setTimeout(triggerPrint, 300);
        } catch (e) {
            // The download above already gave the payer something real to work with.
        }
    }

    /**
     * A real PDF - the exact same render PayForceReceiptPdf.page already produces for the (currently
     * disabled) email attachment - is what a payer actually wants from Print/download, so this is
     * tried first. It is not guaranteed: PayForceReceiptPdfControllerGuest.getReceiptPdfBase64's own
     * header explains why this call has already failed for one identity in this org (the Automated
     * Process user) even though the reasoning says a real user's own request should not hit the
     * same wall. Rather than find out the hard way for every audience, any failure here falls back
     * to the plain HTML download that is already proven to work - a payer always leaves with a
     * file either way, a PDF when the call succeeds and an HTML receipt when it does not.
     */
    async downloadPdfThenFallBackToHtml(data, markup) {
        try {
            /*
             * `|| null` on every optional field, not left as whatever `data` happens to carry: the
             * Guest-audience shape (PayForceCheckoutControllerGuest.GuestReceipt) has no
             * merchantAddress/merchantContactEmail/paymentRequestName fields at all, so those come
             * through as `undefined` for a Guest payer - and JSON.stringify drops an undefined-valued
             * key entirely rather than sending it as null. A live Guest checkout Print crashed with an
             * opaque "An internal server error has occurred" until this coalesced every optional
             * parameter to an explicit null, confirmed against the running site - the Apex method
             * itself was never reached; this is a parameter-binding failure, not something its own
             * try/catch could ever have caught.
             *
             * merchantLogoUrl is deliberately NOT sent at all, for the same reason the PDF template no
             * longer renders it: this field is not a URL here, it is a full data: URI - tens of
             * thousands of base64 characters, this org's actual merchant logo is embedded inline
             * rather than hosted. Sending that as a request parameter is what was actually behind the
             * crash above, confirmed by capturing the real request body live: the request itself
             * failed before Apex ever ran, on a parameter no template has used since the image was
             * pulled from PayForceReceiptPdf.page.
             */
            const base64 = await getReceiptPdfBase64({
                merchant: data.merchantDisplay,
                ref: data.referenceDisplay,
                amountText: data.amountText,
                dateText: data.dateText,
                methodText: data.methodDisplay,
                txn: data.transactionDisplay,
                status: data.status,
                merchantAddress: data.merchantAddress || null,
                merchantEmail: data.merchantContactEmail || null,
                paymentRequestName: data.paymentRequestName || null,
                payerName: data.payerName || null
            });
            this.downloadDataUri(
                `data:application/pdf;base64,${base64}`,
                this.receiptFileName(data.referenceDisplay, 'pdf')
            );
        } catch (e) {
            this.downloadReceipt(markup, data.referenceDisplay);
        }
    }

    /**
     * Saves the same self-contained HTML printNow prints as a real, named file - the fallback when
     * downloadPdfThenFallBackToHtml's own Apex call fails for any reason. Opening the saved file in
     * any browser reproduces the exact print layout, so "print it later" and "keep a copy" are the
     * same click even without a real PDF behind it.
     */
    downloadReceipt(markup, reference) {
        if (typeof btoa === 'undefined') {
            return;
        }
        try {
            // btoa only accepts Latin1 - this is the standard escape/encode round trip for
            // base64-encoding a UTF-8 string (a merchant or payer name can carry any character) in
            // browser JS with no library.
            const base64 = btoa(unescape(encodeURIComponent(markup)));
            this.downloadDataUri(
                `data:text/html;charset=utf-8;base64,${base64}`,
                this.receiptFileName(reference, 'html')
            );
        } catch (e) {
            // Nothing more to do - see printNow's own try/catch around the print attempt for why
            // this must never propagate.
        }
    }

    receiptFileName(reference, extension) {
        return `Receipt-${(reference || 'payment').replace(/[^A-Za-z0-9-]/g, '_')}.${extension}`;
    }

    /**
     * The one download mechanism this component can actually rely on - not Blob + URL.createObjectURL,
     * which this component tried first and which a live test on the real Experience Cloud site
     * rejected outright: "Connecting to 'blob:https://...' violates ... Content-Security-Policy
     * directive: connect-src". A blob: URL is backed by the browser's own object store and has to be
     * resolved by something that reads like a fetch, which is exactly what connect-src (enforced
     * here by Lightning Web Security on top of the org's own CSP) exists to gate. A data: URI
     * carries its entire payload inline in the URL itself - there is nothing left for anything to
     * "connect" to, so there is nothing for that directive to have an opinion about. Confirmed
     * against the same site after the blob: rejection, not assumed from CSP theory alone. Needs no
     * popup permission either, and behaves identically whether this is running for a Guest, a
     * Community payer or internal staff.
     */
    downloadDataUri(dataUri, fileName) {
        if (typeof document === 'undefined') {
            return;
        }
        // Never lets a platform quirk here escape into the caller - this must not be the thing
        // that takes the dialog down, whatever it is running under.
        try {
            const link = document.createElement('a');
            link.href = dataUri;
            link.download = fileName;
            link.style.display = 'none';
            document.body.appendChild(link);
            link.click();
            document.body.removeChild(link);
        } catch (e) {
            // Nothing more to do.
        }
    }

    /**
     * The hidden iframe printNow prints through - created once and reused across calls. Positioned
     * off-screen with real dimensions rather than display:none or 0x0: a zero-sized or undisplayed
     * iframe never gets a real layout/paint pass in some browsers, and print() against it produces a
     * blank page, the exact symptom window.open() itself kept producing here for other reasons.
     */
    printFrame() {
        if (this._printFrame && this._printFrame.isConnected) {
            return this._printFrame;
        }
        const iframe = document.createElement('iframe');
        iframe.setAttribute('aria-hidden', 'true');
        iframe.style.position = 'absolute';
        iframe.style.top = '-10000px';
        iframe.style.left = '-10000px';
        iframe.style.width = '480px';
        iframe.style.height = '720px';
        iframe.style.border = '0';
        document.body.appendChild(iframe);
        this._printFrame = iframe;
        return iframe;
    }

    disconnectedCallback() {
        if (this._printFrame && this._printFrame.parentNode) {
            this._printFrame.parentNode.removeChild(this._printFrame);
        }
    }

    handleCloseClick() {
        this.closeDialog();
    }

    handleContinueClick() {
        this.dispatchEvent(new CustomEvent('continue'));
    }

    handlePrintClick() {
        this.printNow();
    }

    /**
     * The dialog's own native close event - fires for closeDialog()'s dialog.close() call, but also
     * for the Escape key, which the browser handles entirely on its own.
     */
    handleDialogClosed() {
        if (typeof document !== 'undefined' && document.body) {
            document.body.style.overflow = this._bodyOverflow || '';
        }
        this.dispatchEvent(new CustomEvent('close'));
    }

    get hasReceipt() {
        return Boolean(this.rawReceipt) && !this.loading && !this.error && this.rawReceipt.valid !== false;
    }

    get showContinue() {
        return Boolean(this.continueLabel) && this.hasReceipt;
    }

    get isFailed() {
        return Boolean(this.rawReceipt && FAILURE_STATUSES.has(this.rawReceipt.status));
    }

    get statusIconClass() {
        return this.isFailed ? 'pr-check-icon pr-check-fail' : 'pr-check-icon pr-check-ok';
    }

    get headline() {
        return this.isFailed ? 'Payment Failed' : 'Payment Successful';
    }

    get hasLogo() {
        return Boolean(this.rawReceipt && this.rawReceipt.merchantLogoUrl);
    }

    get logoUrl() {
        return this.rawReceipt ? this.rawReceipt.merchantLogoUrl : null;
    }

    /** Adds every formatted/derived field the template reads, without mutating the Apex response. */
    get receipt() {
        const data = this.rawReceipt;
        if (!data) {
            return null;
        }
        return {
            ...data,
            amountText: this.money(data.amount, data.currencyCode),
            dateText: this.dateTime(data.capturedDate),
            payerDisplay: data.payerName || EMPTY_VALUE,
            methodDisplay: data.methodType || EMPTY_VALUE,
            referenceDisplay: data.name || EMPTY_VALUE,
            transactionDisplay: data.transactionToken || EMPTY_VALUE,
            merchantDisplay: data.merchantName || EMPTY_VALUE
        };
    }

    money(value, currencyCode) {
        if (value === null || value === undefined) {
            return EMPTY_VALUE;
        }
        try {
            return new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: currencyCode || 'USD',
                maximumFractionDigits: 2
            }).format(Number(value));
        } catch (e) {
            return `${currencyCode || ''} ${value}`.trim();
        }
    }

    dateTime(iso) {
        if (!iso) {
            return EMPTY_VALUE;
        }
        return new Date(iso).toLocaleString(undefined, {
            day: 'numeric',
            month: 'short',
            year: 'numeric',
            hour: '2-digit',
            minute: '2-digit'
        });
    }

    /** Escapes text before it is written into the print window's HTML - see printNow/printableMarkup. */
    escapeHtml(value) {
        const map = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };
        return String(value === null || value === undefined ? '' : value).replace(/[&<>"']/g, (ch) => map[ch]);
    }

    /** One label/value row inside a printable receipt table - see printableMarkup. */
    detailRow(label, value, esc) {
        return (
            '<tr>' +
            `<td class="pr-kv-label">${esc(label)}</td>` +
            `<td class="pr-kv-value">${esc(value)}</td>` +
            '</tr>'
        );
    }

    /**
     * A small, self-contained HTML document for the print popup - an invoice-style layout (merchant
     * letterhead, a Summary, a Transaction block, and Recipient Details when there is an address to
     * show) rather than the compact on-screen dialog, because this is the copy a payer keeps or hands
     * to someone else, not a glance-and-close confirmation.
     *
     * Deliberately not a serialisation of this component's own shadow DOM: printNow opens a fresh
     * window with no access to this component's scoped styles at all, so the markup and every style
     * it needs travel together in one string. Every interpolated value passes through escapeHtml
     * first - this is written with document.write into a real document, so an unescaped merchant
     * name or payer name (both ultimately typed by someone) would be a stored-XSS vector otherwise.
     */
    printableMarkup(data) {
        const esc = (value) => this.escapeHtml(value);
        const row = (label, value) => this.detailRow(label, value, esc);

        const logo = data.merchantLogoUrl
            ? `<img src="${esc(data.merchantLogoUrl)}" alt="" class="pr-logo" />`
            : '';
        const addressHtml = data.merchantAddress
            ? `<p class="pr-merchant-line">${esc(data.merchantAddress).split('\n').join('<br/>')}</p>`
            : '';
        const emailHtml = data.merchantContactEmail
            ? `<p class="pr-merchant-line">${esc(data.merchantContactEmail)}</p>`
            : '';

        const paymentRequestTable = data.paymentRequestName
            ? `<table class="pr-kv">${row('Payment Request', data.paymentRequestName)}</table>`
            : '';

        const summaryTable =
            '<table class="pr-kv">' +
            row(`Payment to ${data.merchantDisplay}`, data.amountText) +
            row('Amount charged', data.amountText) +
            '</table>';

        const transactionTable =
            '<table class="pr-kv">' +
            row('Transaction #', data.transactionDisplay) +
            row('Amount Paid', data.amountText) +
            row('Date Paid', data.dateText) +
            row('Payment Method', data.methodDisplay) +
            row('Status', data.status || EMPTY_VALUE) +
            '</table>';

        // Name only, deliberately - a payer's address is not something this app safely reads back for
        // a Community licence (see PayForceMyPaymentsController.getPaymentDetail's own header on why
        // Payer_Account__r cannot be traversed here), so the section says what is real and no more.
        const recipientSection = data.payerDisplay && data.payerDisplay !== EMPTY_VALUE
            ? '<div class="pr-section-head">Recipient Details</div>' +
              `<table class="pr-kv">${row('Recipient Name', data.payerDisplay)}</table>`
            : '';

        const footer = data.merchantContactEmail
            ? `<p class="pr-footer">If you have any questions, contact us at ${esc(data.merchantContactEmail)}.</p>`
            : '';

        const title = data.referenceDisplay ? `Receipt - ${esc(data.referenceDisplay)}` : 'Receipt';
        const checkColor = this.isFailed ? '#ba0517' : '#04763f';

        return (
            '<!DOCTYPE html><html><head><meta charset="utf-8"><title>' +
            title +
            '</title><style>' +
            "*{box-sizing:border-box;}body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;margin:0;padding:28px 26px 40px;color:#16171a;background:#ffffff;}" +
            '.pr-wrap{max-width:520px;margin:0 auto;}' +
            '.pr-topbar{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:6px;}' +
            `.pr-status{display:flex;align-items:center;gap:8px;font-size:16px;font-weight:800;}` +
            `.pr-dot{width:22px;height:22px;border-radius:50%;background:${checkColor};color:#ffffff;display:inline-flex;align-items:center;justify-content:center;font-size:12px;flex:none;}` +
            '.pr-date{font-size:12px;color:#706e6b;margin:0 0 18px;}' +
            '.pr-amount{font-size:26px;font-weight:800;margin:0 0 20px;}' +
            '.pr-letterhead{display:flex;align-items:flex-start;justify-content:space-between;gap:16px;padding-bottom:16px;border-bottom:1px solid #e3e4e8;margin-bottom:14px;}' +
            '.pr-merchant-name{font-size:14.5px;font-weight:800;margin:0 0 4px;}' +
            '.pr-merchant-line{font-size:11.5px;color:#3e3e3c;margin:0;line-height:1.5;}' +
            '.pr-logo{max-height:40px;max-width:160px;object-fit:contain;flex:none;}' +
            '.pr-section-head{font-size:10.5px;font-weight:800;letter-spacing:.06em;text-transform:uppercase;color:#3e3e3c;background:#f1f1f0;padding:6px 10px;margin:16px 0 0;border-radius:4px;}' +
            'table.pr-kv{width:100%;border-collapse:collapse;margin:0 0 4px;}' +
            '.pr-kv-label{padding:8px 10px;color:#706e6b;font-size:12.5px;border-bottom:1px solid #ecedf1;}' +
            '.pr-kv-value{padding:8px 10px;color:#16171a;font-size:12.5px;font-weight:700;text-align:right;border-bottom:1px solid #ecedf1;}' +
            '.pr-footer{margin:22px 0 0;padding-top:12px;border-top:1px solid #ecedf1;font-size:11px;color:#706e6b;text-align:center;}' +
            '@media print{body{padding:0;}}' +
            '</style></head><body><div class="pr-wrap">' +
            '<div class="pr-topbar">' +
            `<div class="pr-status"><span class="pr-dot">${this.isFailed ? '&#10005;' : '&#10003;'}</span>${esc(
                this.headline
            )}</div>` +
            '</div>' +
            `<p class="pr-date">${esc(data.dateText)}</p>` +
            `<p class="pr-amount">${esc(data.amountText)}</p>` +
            '<div class="pr-letterhead"><div>' +
            `<p class="pr-merchant-name">${esc(data.merchantDisplay)}</p>${addressHtml}${emailHtml}` +
            `</div>${logo}</div>` +
            paymentRequestTable +
            '<div class="pr-section-head">Summary</div>' +
            summaryTable +
            '<div class="pr-section-head">Transaction</div>' +
            transactionTable +
            recipientSection +
            footer +
            '</div></body></html>'
        );
    }
}