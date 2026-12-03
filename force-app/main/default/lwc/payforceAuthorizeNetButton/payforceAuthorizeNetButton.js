/**
 * payforceAuthorizeNetButton
 * ==========================
 * Hosts the Authorize.Net card fields - or, in mode 'bank', the eCheck bank fields - inline, inside an
 * iframe pointed at the PayForceAcceptJsFields
 * static resource, and turns the payer's single "Pay securely" press into an opaqueData token: the
 * surface calls tokenize(), the frame validates every field and hands the card to Accept.js, and the
 * outcome comes back as accepttoken or accepterror. There is no second popup and no second Pay.
 *
 * It used to host AcceptUI's lightbox instead, which is why "Pay securely" opened a modal with its
 * own "Pay" button. AcceptUI cannot be driven without that popup, so the fields moved here.
 *
 * WHY AN IFRAME, AND A STATIC RESOURCE
 * Lightning Web Security fetches and sandboxes any <script> an LWC inserts, and Accept.js sends no
 * CORS headers, so it can never load from this component - confirmed live against AcceptUI.js, the
 * same failure. A same-origin Static Resource loads it as a plain <script src>, needs no CSP Trusted
 * Site for the frame itself, and has no login gate for a Guest payer. It also keeps the card number
 * out of this component's JS: what crosses back is a token and nothing else. See the resource's own
 * header for the PCI consequence of the fields being ours rather than Authorize.Net's.
 *
 * THE MESSAGES
 * frame -> here: hello (listener is up: send the theme), ready / loaderror (Accept.js loaded or not),
 *                height (the frame's content height), result (a tokenize outcome).
 * here -> frame: init (theme + disabled), tokenize (with an id, so a late answer to a timed-out
 *                request can never be mistaken for the current one).
 * Both sides check the message's source, and this side its origin, before acting on it.
 */
import { LightningElement, api } from 'lwc';
import ACCEPT_JS_FIELDS from '@salesforce/resourceUrl/PayForceAcceptJsFields';

const CMD_SOURCE = 'payforce-acceptjs-cmd';
const EVENT_SOURCE = 'payforce-acceptjs';

const LOAD_ERROR_MESSAGE = 'Could not load the payment form. Please refresh and try again.';
const TIMEOUT_MESSAGE = 'The payment form did not respond. Please try again.';
const TOKENIZE_TIMEOUT_MS = 25000;

/** Keeps a bad height message from collapsing the fields or pushing the button off the screen. */
const MIN_FRAME_HEIGHT = 60;
const MAX_FRAME_HEIGHT = 400;

export default class PayforceAuthorizeNetButton extends LightningElement {
    /** Authorize.Net's Public Client Key - Gateway_Connection__c.Publishable_Key__c. Not a secret. */
    @api publicClientKey;
    /** Authorize.Net's API Login ID. Also not a secret - see PayForceCheckoutController's field doc. */
    @api apiLoginId;
    /** 'Sandbox' or 'Live', picking which of Authorize.Net's two Accept.js scripts the frame loads. */
    @api environment = 'Sandbox';

    /**
     * {ink, line, accent, muted, font, fontSize} - the surface's own theme, so the fields read as part
     * of the same form. Sent on every change; the frame ignores keys it does not know.
     */
    @api
    get theme() {
        return this._theme;
    }
    set theme(value) {
        this._theme = value;
        this.sendInit();
    }

    /** True while the payment is in flight or done: the inputs stop taking keystrokes. */
    @api
    get disabled() {
        return this._disabled;
    }
    set disabled(value) {
        this._disabled = value === true;
        this.sendInit();
    }

    /**
     * 'card' (the default) or 'bank': which fields the frame shows and which Accept.js data it
     * tokenises. Sent to the frame rather than baked into its URL, so switching chips swaps the fields
     * in place without reloading Accept.js.
     */
    @api
    get mode() {
        return this._mode;
    }
    set mode(value) {
        this._mode = value === 'bank' ? 'bank' : 'card';
        this.sendInit();
    }

    _theme;
    _disabled = false;
    _mode = 'card';
    _boundHandleMessage;
    _ready = false;
    _loadFailed = false;
    _pending = null;
    _sequence = 0;

    frameHeight = 130;

    get bridgeUrl() {
        if (!this.apiLoginId || !this.publicClientKey) {
            return null;
        }
        const params = new URLSearchParams({
            apiLoginId: this.apiLoginId,
            publicClientKey: this.publicClientKey,
            environment: this.environment || 'Sandbox'
        });
        return `${ACCEPT_JS_FIELDS}?${params.toString()}`;
    }

    get bridgeOrigin() {
        try {
            return new URL(this.bridgeUrl, window.location.href).origin;
        } catch (e) {
            return null;
        }
    }

    get frameStyle() {
        return `height:${this.frameHeight}px`;
    }

    connectedCallback() {
        this._boundHandleMessage = (event) => this.handleMessage(event);
        window.addEventListener('message', this._boundHandleMessage);
    }

    disconnectedCallback() {
        if (this._boundHandleMessage) {
            window.removeEventListener('message', this._boundHandleMessage);
        }
        if (this._pending) {
            clearTimeout(this._pending.timer);
            this._pending = null;
        }
    }

    handleFrameLoad() {
        this.sendInit();
    }

    handleMessage(event) {
        if (!event.data || event.data.source !== EVENT_SOURCE) {
            return;
        }
        if (this.bridgeOrigin && event.origin !== this.bridgeOrigin) {
            return;
        }
        const message = event.data;
        if (message.type === 'hello') {
            this.sendInit();
        } else if (message.type === 'ready') {
            this._ready = true;
        } else if (message.type === 'loaderror') {
            this._loadFailed = true;
        } else if (message.type === 'height') {
            const value = Number(message.value);
            if (Number.isFinite(value)) {
                this.frameHeight = Math.min(MAX_FRAME_HEIGHT, Math.max(MIN_FRAME_HEIGHT, value));
            }
        } else if (message.type === 'result') {
            this.handleResult(message);
        }
    }

    sendInit() {
        const frame = this.template.querySelector('iframe');
        if (frame && frame.contentWindow && this.bridgeOrigin) {
            frame.contentWindow.postMessage(
                { source: CMD_SOURCE, type: 'init', theme: this._theme || {}, disabled: this._disabled, mode: this._mode },
                this.bridgeOrigin
            );
        }
    }

    /**
     * Asks the frame to validate its fields and tokenise the card.
     *
     * Resolves once the outcome has been dispatched as accepttoken or accepterror - the promise
     * carries no value, so the surface only uses it to know the attempt is over. A second call while
     * one is in flight joins the first rather than starting another token.
     *
     * @param {{name?: string}} [details] the account holder's name for a bank debit. Not sensitive, so
     *        it travels here rather than being typed twice; a card ignores it.
     */
    @api
    tokenize(details) {
        if (this._pending) {
            return this._pending.promise;
        }
        const frame = this.template.querySelector('iframe');
        if (!frame || !frame.contentWindow || !this.bridgeOrigin || this._loadFailed || !this._ready) {
            this.reportError(LOAD_ERROR_MESSAGE);
            return Promise.resolve();
        }

        const id = String(++this._sequence);
        const promise = new Promise((resolve) => {
            const timer = setTimeout(() => this.finish(id, { ok: false, error: TIMEOUT_MESSAGE }), TOKENIZE_TIMEOUT_MS);
            this._pending = { id, resolve, timer };
        });
        this._pending.promise = promise;
        frame.contentWindow.postMessage(
            { source: CMD_SOURCE, type: 'tokenize', id, name: (details && details.name) || '' },
            this.bridgeOrigin
        );
        return promise;
    }

    handleResult(message) {
        this.finish(String(message.id), message);
    }

    /** Ignores an answer to anything but the request in flight. */
    finish(id, outcome) {
        const pending = this._pending;
        if (!pending || pending.id !== id) {
            return;
        }
        clearTimeout(pending.timer);
        this._pending = null;

        if (outcome.ok === true && outcome.token) {
            // bank is present only for a bank debit - {bankName} - and absent for a card, so a card's
            // event is exactly what it always was.
            const detail = outcome.bank ? { token: outcome.token, bank: outcome.bank } : { token: outcome.token };
            this.dispatchEvent(new CustomEvent('accepttoken', { detail, bubbles: true, composed: true }));
        } else if (outcome.inline === true && !outcome.error) {
            // A field problem the frame has already shown beside the field - not repeated under the button.
        } else {
            this.reportError(outcome.error);
        }
        pending.resolve();
    }

    reportError(message) {
        this.dispatchEvent(
            new CustomEvent('accepterror', {
                detail: { message: message || 'The card was not accepted. Please try again.' },
                bubbles: true,
                composed: true
            })
        );
    }
}
