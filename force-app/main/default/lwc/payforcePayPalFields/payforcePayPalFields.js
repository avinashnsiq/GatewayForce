/**
 * payforcePayPalFields
 * ====================
 * Hosts PayPal Card Fields inline, inside an iframe pointed at the PayForcePayPalFields static
 * resource, so a guest payer pays on this page and the page's own "Pay securely" press submits them.
 *
 * WHY AN IFRAME, AND A STATIC RESOURCE
 * On the guest page PayPal's SDK, loaded by an LWC, is told the page's address is "about://" (Lightning
 * Web Security runs the script in a sandbox whose own location is about:blank), so every field iframe
 * never answers and the boxes stay empty. In a same-origin Static Resource frame the SDK runs in an
 * ordinary browsing context and sees the real address. The card number is still typed into PayPal's own
 * iframes - the frame only holds their containers - so it never reaches this component or Apex. See the
 * resource's own header.
 *
 * THE MESSAGES
 * frame -> here: hello (listener is up: send the theme), ready / ineligible / loaderror (the fields
 *                are up, or cannot be), height, createOrder (PayPal wants an order id), approve (the
 *                payer's card was accepted for that order), error, submitDone / submitError.
 * here -> frame: init (theme, PayPal's own field style, disabled), orderResult, submit.
 * Both sides check the message's source, and this side its origin, before acting on it.
 *
 * HOW A PAGE USES IT
 * start({...}) hands over the Client ID, the currency and three callbacks, and resolves once the
 * fields are painted (or rejects, so the page can fall back to PayPal's own checkout page).
 * submit() runs PayPal's card submit: it asks createOrder for an order id, PayPal charges the card
 * for it, and onApprove is called with that order id.
 */
import { LightningElement, api } from 'lwc';
import PAYPAL_FIELDS from '@salesforce/resourceUrl/PayForcePayPalFields';
import { paypalStyleFromTheme } from 'c/payforceGatewayLoader';

const CMD_SOURCE = 'payforce-paypal-cmd';
const EVENT_SOURCE = 'payforce-paypal';

/** How long start() waits for the SDK to load and the three fields to paint before giving up. */
const READY_TIMEOUT_MS = 20000;
const SUBMIT_TIMEOUT_MS = 60000;

/** Keeps a bad height message from collapsing the fields or pushing the button off the screen. */
const MIN_FRAME_HEIGHT = 60;
const MAX_FRAME_HEIGHT = 400;

export default class PayforcePayPalFields extends LightningElement {
    /** {ink, line, accent, muted, font, fontSize} - the surface's own theme, sent on every change. */
    @api
    get theme() {
        return this._theme;
    }
    set theme(value) {
        this._theme = value;
        this.sendInit();
    }

    /** True while the payment is in flight or done: the fields stop taking keystrokes. */
    @api
    get disabled() {
        return this._disabled;
    }
    set disabled(value) {
        this._disabled = value === true;
        this.sendInit();
    }

    _theme;
    _disabled = false;
    _boundHandleMessage;
    _config = null;
    _ready = null;
    _pendingSubmit = null;
    _sequence = 0;

    frameUrl;
    frameHeight = 130;

    get frameStyle() {
        return `height:${this.frameHeight}px`;
    }

    get frameOrigin() {
        try {
            return this.frameUrl ? new URL(this.frameUrl, window.location.href).origin : null;
        } catch (e) {
            return null;
        }
    }

    connectedCallback() {
        this._boundHandleMessage = (event) => this.handleMessage(event);
        window.addEventListener('message', this._boundHandleMessage);
    }

    disconnectedCallback() {
        if (this._boundHandleMessage) {
            window.removeEventListener('message', this._boundHandleMessage);
        }
        if (this._ready) {
            clearTimeout(this._ready.timer);
            this._ready = null;
        }
        if (this._pendingSubmit) {
            clearTimeout(this._pendingSubmit.timer);
            this._pendingSubmit = null;
        }
    }

    /**
     * Loads the frame and brings the three fields up.
     *
     * @param {{clientId: string, currencyCode: string,
     *          createOrder: function(): Promise<string>,
     *          onApprove: function(string): void,
     *          onError: function(string, boolean): void}} config
     *        createOrder resolves with a PayPal order id (or throws); onApprove gets that order id once
     *        the card is accepted; onError gets a message and whether the fields were already painted.
     * @returns {Promise<void>} resolves when the fields are painted; rejects if PayPal cannot show them
     */
    @api
    start(config) {
        if (this._ready) {
            return this._ready.promise;
        }
        this._config = config;
        const promise = new Promise((resolve, reject) => {
            const timer = setTimeout(
                () => this.settleReady(false, new Error('PayPal Card Fields did not finish loading.')),
                READY_TIMEOUT_MS
            );
            this._ready = { resolve, reject, timer };
        });
        this._ready.promise = promise;
        const params = new URLSearchParams({
            clientId: config.clientId,
            currency: config.currencyCode || 'USD'
        });
        this.frameUrl = `${PAYPAL_FIELDS}?${params.toString()}`;
        return promise;
    }

    /**
     * Runs PayPal's card submit with the payer's name. Resolves once PayPal has finished with the card;
     * by then onApprove has been called with the order id. Rejects with PayPal's message if it declined.
     */
    @api
    submit(options) {
        if (this._pendingSubmit) {
            return this._pendingSubmit.promise;
        }
        const frame = this.template.querySelector('iframe');
        if (!frame || !frame.contentWindow || !this.frameOrigin) {
            return Promise.reject(new Error('The card form is not ready yet.'));
        }
        const id = String(++this._sequence);
        const promise = new Promise((resolve, reject) => {
            const timer = setTimeout(() => this.finishSubmit(id, false, 'The payment did not respond. Please try again.'), SUBMIT_TIMEOUT_MS);
            this._pendingSubmit = { id, resolve, reject, timer };
        });
        this._pendingSubmit.promise = promise;
        frame.contentWindow.postMessage(
            { source: CMD_SOURCE, type: 'submit', id, cardholderName: (options && options.cardholderName) || '' },
            this.frameOrigin
        );
        return promise;
    }

    handleFrameLoad() {
        this.sendInit();
    }

    handleMessage(event) {
        if (!event.data || event.data.source !== EVENT_SOURCE) {
            return;
        }
        if (this.frameOrigin && event.origin !== this.frameOrigin) {
            return;
        }
        const message = event.data;
        switch (message.type) {
            case 'hello':
                this.sendInit();
                break;
            case 'ready':
                this.settleReady(true);
                break;
            case 'ineligible':
                this.settleReady(false, new Error('PayPal Card Fields is not available for this payer.'));
                break;
            case 'loaderror':
                this.settleReady(false, new Error(message.message || 'PayPal Card Fields could not be loaded.'));
                break;
            case 'height': {
                const value = Number(message.value);
                if (Number.isFinite(value)) {
                    this.frameHeight = Math.min(MAX_FRAME_HEIGHT, Math.max(MIN_FRAME_HEIGHT, value));
                }
                break;
            }
            case 'createOrder':
                this.handleCreateOrder(String(message.id));
                break;
            case 'approve':
                if (this._config && this._config.onApprove) {
                    this._config.onApprove(message.orderId);
                }
                break;
            case 'error':
                if (this._config && this._config.onError) {
                    this._config.onError(message.message, message.rendered === true);
                }
                break;
            case 'submitDone':
                this.finishSubmit(String(message.id), true);
                break;
            case 'submitError':
                this.finishSubmit(String(message.id), false, message.message);
                break;
            default:
                break;
        }
    }

    sendInit() {
        const frame = this.template.querySelector('iframe');
        if (!frame || !frame.contentWindow || !this.frameOrigin) {
            return;
        }
        let fieldStyle = {};
        try {
            fieldStyle = paypalStyleFromTheme(this.template.host);
        } catch (e) {
            // No theme to read yet - PayPal's defaults apply.
        }
        frame.contentWindow.postMessage(
            { source: CMD_SOURCE, type: 'init', theme: this._theme || {}, fieldStyle, disabled: this._disabled },
            this.frameOrigin
        );
    }

    async handleCreateOrder(id) {
        const frame = this.template.querySelector('iframe');
        if (!frame || !frame.contentWindow || !this.frameOrigin) {
            return;
        }
        let reply;
        try {
            const orderId = await this._config.createOrder();
            reply = { source: CMD_SOURCE, type: 'orderResult', id, orderId };
        } catch (error) {
            reply = { source: CMD_SOURCE, type: 'orderResult', id, error: (error && error.message) || '' };
        }
        frame.contentWindow.postMessage(reply, this.frameOrigin);
    }

    settleReady(ok, error) {
        const ready = this._ready;
        if (!ready) {
            return;
        }
        clearTimeout(ready.timer);
        if (ok) {
            ready.resolve();
        } else {
            // Leave _ready in place: a second start() joins this outcome instead of reloading the frame.
            ready.reject(error);
        }
    }

    finishSubmit(id, ok, message) {
        const pending = this._pendingSubmit;
        if (!pending || pending.id !== id) {
            return;
        }
        clearTimeout(pending.timer);
        this._pendingSubmit = null;
        if (ok) {
            pending.resolve();
        } else {
            pending.reject(new Error(message || 'The card was not accepted. Please try again.'));
        }
    }
}
