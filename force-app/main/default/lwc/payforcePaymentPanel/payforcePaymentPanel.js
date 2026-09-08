/**
 * payforcePaymentPanel
 * --------------------
 * The Lift and Sheen surface: the card that states what is about to be authorised. It is pure
 * presentation. It talks to no Apex, wires no data, owns no state and fires nothing - the
 * parent hands it six values and drops the commit control into its slot.
 *
 * Public API - exactly the six properties in the build contract:
 *   amount           Decimal  the figure to authorise
 *   currencyCode     String   ISO 4217 code used to format that figure
 *   invoiceReference String   the merchant's own reference for this request
 *   dueDate          Date     when the request falls due
 *   merchantName     String   who is being paid
 *   busy             Boolean  a callout is in flight; the surface stops inviting interaction
 *
 * Every one of those can arrive null: PayForceCheckoutController deliberately nulls the whole
 * detail set when a link fails validation, and Payment_Request__c.Due_Date__c and the invoice
 * reference are optional even on a valid link. Every getter below therefore treats absence as a
 * normal case rather than an error, and the template simply omits what it has not been given.
 *
 * SLOT. The action is slotted, not built in, so the panel never needs to know that
 * payforceCaptureButton exists, never re-renders it, and cannot get between a click and its
 * parent. `<slot name="action">` is the contract's slot; an unnamed slot sits beside it so
 * content passed without a slot attribute still lands in the action row instead of being
 * silently dropped by the shadow root.
 *
 * SECURITY. No card number, no CVV, no token, no gateway secret is a property of this
 * component, is rendered by it, or is logged by it. It displays an amount, a currency, a
 * reference, a date and a name - nothing else exists here to leak.
 *
 * The lift, the glow, the sweeping highlight, the spring easing and the reduced-motion
 * behaviour all live in payforcePaymentPanel.css. This file owns no colour, no geometry and no
 * timing; it owns formatting and the single state class.
 */
import { LightningElement, api } from 'lwc';

/** Shown in place of the figure when no amount was supplied. */
const EM_DASH = '—';

/** ISO 4217 is exactly three letters. Anything else must not reach Intl's currency style. */
const CURRENCY_CODE_PATTERN = /^[A-Za-z]{3}$/;

/** Apex serialises a Date as a plain YYYY-MM-DD string, with no time and no zone. */
const ISO_DATE_PATTERN = /^(\d{4})-(\d{2})-(\d{2})/;

/**
 * Passing undefined as the locale makes Intl use the runtime's own default, which inside
 * Lightning is the running user's locale. That is deliberately preferred over importing
 * @salesforce/i18n/locale: it keeps this component dependency-free and identical in a jest
 * environment, and the user's locale is already what the platform sets on the document.
 */
const RUNTIME_LOCALE = undefined;

export default class PayforcePaymentPanel extends LightningElement {
    /** The figure to authorise. A Decimal from Apex arrives as a number; a numeric string is accepted too. */
    @api amount;

    /** ISO 4217 code, e.g. USD. Blank or malformed degrades to an unsymbolised figure rather than throwing. */
    @api currencyCode;

    /** The merchant's own reference for this request. Omitted from the meta row when absent. */
    @api invoiceReference;

    /** When the request falls due. Omitted from the meta row when absent. */
    @api dueDate;

    /** Who is being paid. Omitted from the header when absent. */
    @api merchantName;

    /**
     * True while the parent has a gateway callout in flight. The panel does not become
     * disabled - it holds a slotted control that manages its own availability - but it stops
     * offering the lift and the sheen, because a surface that keeps inviting the cursor during
     * a callout is telling the user something untrue.
     */
    @api busy = false;

    /* -------------------------------------------------------------------------------------
     * The figure
     * ----------------------------------------------------------------------------------- */

    /**
     * Coerces `amount` to a usable number. A template that writes amount="49.50" hands over a
     * string, and Apex hands over null far more often than it hands over a value.
     *
     * @returns {number|null} a finite number, or null when there is nothing to show
     */
    get numericAmount() {
        const raw = this.amount;
        if (raw === null || raw === undefined || raw === '') {
            return null;
        }
        const value = typeof raw === 'string' ? Number(raw.trim()) : Number(raw);
        return Number.isFinite(value) ? value : null;
    }

    /**
     * The currency code, uppercased, but only when it is shaped like an ISO 4217 code.
     * Intl.NumberFormat throws a RangeError on anything else, and a checkout panel must not
     * blow up because a Merchant__c row carries a stray value in Default_Currency__c.
     *
     * @returns {string} a three-letter uppercase code, or an empty string
     */
    get resolvedCurrencyCode() {
        const raw = this.currencyCode;
        if (raw === null || raw === undefined) {
            return '';
        }
        const text = String(raw).trim();
        return CURRENCY_CODE_PATTERN.test(text) ? text.toUpperCase() : '';
    }

    /**
     * The figure, formatted with Intl.NumberFormat.
     *
     * Currency style first, so the user sees the symbol and the grouping their own locale uses.
     * Two fraction digits are pinned rather than left to the currency's own default: this
     * number sits in a tabular-nums column beside a hairline, and a figure that silently
     * changes width between 1,200 and 1,200.50 destroys that alignment.
     *
     * Three fallbacks, in order: an unrecognised-but-well-formed code that Intl still rejects
     * degrades to a plain decimal with the code in front; a missing code degrades to a plain
     * decimal; a missing amount degrades to an em dash, with the template supplying an
     * off-screen explanation for screen readers.
     *
     * @returns {string} the rendered figure
     */
    get formattedAmount() {
        const value = this.numericAmount;
        if (value === null) {
            return EM_DASH;
        }

        const code = this.resolvedCurrencyCode;
        if (code) {
            try {
                return new Intl.NumberFormat(RUNTIME_LOCALE, {
                    style: 'currency',
                    currency: code,
                    minimumFractionDigits: 2,
                    maximumFractionDigits: 2
                }).format(value);
            } catch (error) {
                // Intl rejected the code. Fall through to the plain form below rather than
                // failing the render - the amount matters more than the symbol.
            }
        }

        const plain = new Intl.NumberFormat(RUNTIME_LOCALE, {
            minimumFractionDigits: 2,
            maximumFractionDigits: 2
        }).format(value);

        return code ? `${code} ${plain}` : plain;
    }

    /** @returns {boolean} true when the figure is an em dash and needs an assistive explanation */
    get amountUnavailable() {
        return this.numericAmount === null;
    }

    /* -------------------------------------------------------------------------------------
     * The meta row
     * ----------------------------------------------------------------------------------- */

    /**
     * Apex hands over a Date as 'YYYY-MM-DD'. Feeding that straight to `new Date()` parses it
     * as UTC midnight, which renders as the PREVIOUS day for every user west of Greenwich - a
     * due date that silently moves is worse than no due date at all. So the parts are pulled
     * out and a local-midnight Date is built from them.
     *
     * @returns {Date|null} a local Date, or null when there is nothing parseable
     */
    get parsedDueDate() {
        const raw = this.dueDate;
        if (raw === null || raw === undefined || raw === '') {
            return null;
        }

        if (raw instanceof Date) {
            return Number.isNaN(raw.getTime()) ? null : raw;
        }

        if (typeof raw === 'number') {
            const fromEpoch = new Date(raw);
            return Number.isNaN(fromEpoch.getTime()) ? null : fromEpoch;
        }

        const text = String(raw).trim();
        const parts = ISO_DATE_PATTERN.exec(text);
        if (parts) {
            const local = new Date(Number(parts[1]), Number(parts[2]) - 1, Number(parts[3]));
            return Number.isNaN(local.getTime()) ? null : local;
        }

        const parsed = new Date(text);
        return Number.isNaN(parsed.getTime()) ? null : parsed;
    }

    /**
     * @returns {string} the due date in the user's own locale, or an empty string
     */
    get formattedDueDate() {
        const parsed = this.parsedDueDate;
        if (parsed === null) {
            return '';
        }
        try {
            return new Intl.DateTimeFormat(RUNTIME_LOCALE, {
                day: 'numeric',
                month: 'short',
                year: 'numeric'
            }).format(parsed);
        } catch (error) {
            // Unreachable with a valid Date, but a formatter failure must not cost the render.
            return String(this.dueDate);
        }
    }

    /** @returns {boolean} true when there is a due date worth a meta cell */
    get hasDueDate() {
        return this.formattedDueDate.length > 0;
    }

    /** @returns {string} the invoice reference, trimmed */
    get resolvedInvoiceReference() {
        return this.textOf(this.invoiceReference);
    }

    /** @returns {boolean} true when there is a reference worth a meta cell */
    get hasInvoiceReference() {
        return this.resolvedInvoiceReference.length > 0;
    }

    /** @returns {boolean} true when the meta row has at least one cell, so the row itself renders */
    get hasMeta() {
        return this.hasInvoiceReference || this.hasDueDate;
    }

    /* -------------------------------------------------------------------------------------
     * The header
     * ----------------------------------------------------------------------------------- */

    /** @returns {string} the merchant name, trimmed */
    get resolvedMerchantName() {
        return this.textOf(this.merchantName);
    }

    /** @returns {boolean} true when there is a merchant to name */
    get hasMerchantName() {
        return this.resolvedMerchantName.length > 0;
    }

    /* -------------------------------------------------------------------------------------
     * State
     * ----------------------------------------------------------------------------------- */

    /**
     * Coerces `busy` to a real boolean. A template that writes busy="false" hands over the
     * string 'false', which is truthy and would leave the panel permanently inert.
     *
     * @returns {boolean} true when a callout is in flight
     */
    get isBusy() {
        if (typeof this.busy === 'string') {
            const normalised = this.busy.trim().toLowerCase();
            return normalised !== 'false' && normalised !== '';
        }
        return Boolean(this.busy);
    }

    /**
     * One state class carries the only conditional styling in the component, so the stylesheet
     * owns the lift, the sheen and their suppression, and this file owns none of it.
     *
     * @returns {string} the panel's class attribute
     */
    get panelClass() {
        return this.isBusy ? 'pf-panel pf-panel--busy' : 'pf-panel';
    }

    /** @returns {string} 'true' while the parent's callout is in flight */
    get ariaBusy() {
        return this.isBusy ? 'true' : 'false';
    }

    /* -------------------------------------------------------------------------------------
     * Internals
     * ----------------------------------------------------------------------------------- */

    /**
     * Null and undefined mean "not supplied". Everything else is stringified and trimmed, so a
     * field holding only whitespace is treated as absent rather than rendering an empty cell.
     *
     * @param {*} value the value the parent supplied
     * @returns {string} the trimmed text, or an empty string
     */
    textOf(value) {
        return value === null || value === undefined ? '' : String(value).trim();
    }
}