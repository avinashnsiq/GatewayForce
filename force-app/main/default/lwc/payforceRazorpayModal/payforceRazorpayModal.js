import { LightningElement, api } from 'lwc';
import RAZORPAY_BRIDGE from '@salesforce/resourceUrl/PayForceRazorpayCheckout';

const FRAME_BOOT_TIMEOUT_MS = 20000;

/**
 * payforceRazorpayModal
 * =====================
 * Opens Razorpay Standard Checkout inside a plain same-origin iframe (PayForceRazorpayCheckout)
 * so checkout.js runs outside LWS's lwr_bootstrap_locker sandbox.
 */
export default class PayforceRazorpayModal extends LightningElement {
    isOpen = false;
    isLoading = false;

    _pendingOptions = null;
    _resolve = null;
    _reject = null;
    _frameReady = false;
    _bootTimer = null;
    _boundOnMessage = null;

    get frameUrl() {
        return RAZORPAY_BRIDGE;
    }

    get frameOrigin() {
        try {
            return this.frameUrl ? new URL(this.frameUrl, window.location.href).origin : null;
        } catch (e) {
            return null;
        }
    }

    disconnectedCallback() {
        this._cleanup();
    }

    /**
     * Opens the modal, hands Razorpay options to the bridge iframe, and resolves with:
     *   { response } on payment success, or
     *   { response: null, failureMessage } when the payer closes Razorpay without paying.
     * Rejects if the Razorpay script fails or times out.
     */
    @api
    open(options) {
        this._cleanup();
        this._pendingOptions = options || {};
        this._frameReady = false;
        this.isOpen = true;
        this.isLoading = true;

        return new Promise((resolve, reject) => {
            this._resolve = resolve;
            this._reject = reject;

            this._boundOnMessage = (event) => this._handleMessage(event);
            window.addEventListener('message', this._boundOnMessage);

            // eslint-disable-next-line @lwc/lwc/no-async-operation
            this._bootTimer = window.setTimeout(() => {
                this._finishReject(new Error('Razorpay Checkout did not load in time.'));
            }, FRAME_BOOT_TIMEOUT_MS);
        });
    }

    handleCancel() {
        this._finishResolve({ response: null, failureMessage: '' });
    }

    handleFrameLoad() {
        const frame = this.template.querySelector('iframe.pf-rzp-modal__frame');
        if (frame && this._pendingOptions) {
            this._frameReady = true;
            this._sendOpenCommand(frame);
        }
    }

    _handleMessage(event) {
        const data = event.data;
        if (!data || data.source !== 'payforce-razorpay') {
            return;
        }
        if (this.frameOrigin && event.origin !== this.frameOrigin) {
            return;
        }
        const frame = this.template.querySelector('iframe.pf-rzp-modal__frame');

        if (data.type === 'ready') {
            this._frameReady = true;
            this._sendOpenCommand(frame);
            return;
        }
        if (data.type === 'opened') {
            this._clearBootTimer();
            this.isLoading = false;
            return;
        }
        if (data.type === 'success') {
            this._finishResolve({ response: data.response, failureMessage: '' });
            return;
        }
        if (data.type === 'dismiss') {
            this._finishResolve({ response: null, failureMessage: data.error || '' });
            return;
        }
        if (data.type === 'error') {
            this._finishReject(new Error(data.message || 'Razorpay Checkout could not be loaded.'));
        }
    }

    _sendOpenCommand(frame) {
        if (!this._frameReady || !this._pendingOptions || !frame || !frame.contentWindow) {
            return;
        }
        const origin = window.location.origin && window.location.origin !== 'null'
            ? window.location.origin
            : '*';
        frame.contentWindow.postMessage(
            {
                source: 'payforce-razorpay-cmd',
                type: 'open',
                options: this._pendingOptions
            },
            origin
        );
    }

    _finishResolve(result) {
        const resolve = this._resolve;
        this._cleanup();
        if (resolve) {
            resolve(result);
        }
    }

    _finishReject(error) {
        const reject = this._reject;
        this._cleanup();
        if (reject) {
            reject(error);
        }
    }

    _clearBootTimer() {
        if (this._bootTimer) {
            window.clearTimeout(this._bootTimer);
            this._bootTimer = null;
        }
    }

    _cleanup() {
        this._clearBootTimer();
        if (this._boundOnMessage) {
            window.removeEventListener('message', this._boundOnMessage);
            this._boundOnMessage = null;
        }
        this._pendingOptions = null;
        this._frameReady = false;
        this._resolve = null;
        this._reject = null;
        this.isOpen = false;
        this.isLoading = false;
    }
}
