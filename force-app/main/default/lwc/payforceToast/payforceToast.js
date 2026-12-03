import { LightningElement, api } from 'lwc';

const TOAST_DURATION_MS = 5000;

const VARIANT_CONFIG = {
    success: {
        theme: 'slds-theme_success',
        iconContainer: 'slds-icon-utility-success',
        iconName: 'utility:success'
    },
    error: {
        theme: 'slds-theme_error',
        iconContainer: 'slds-icon-utility-error',
        iconName: 'utility:error'
    },
    warning: {
        theme: 'slds-theme_warning',
        iconContainer: 'slds-icon-utility-warning',
        iconName: 'utility:warning'
    },
    info: {
        theme: 'slds-theme_info',
        iconContainer: 'slds-icon-utility-info',
        iconName: 'utility:info'
    }
};

/**
 * payforceToast
 * =============
 * Shared SLDS toast container that guarantees every toast (success, error, warning, info)
 * automatically closes after 5 seconds (5000 ms), regardless of Lightning Experience or
 * Experience Cloud host behavior.
 */
export default class PayforceToast extends LightningElement {
    toasts = [];
    _nextId = 0;
    _timers = new Map();

    get hasToasts() {
        return this.toasts.length > 0;
    }

    disconnectedCallback() {
        for (const timer of this._timers.values()) {
            window.clearTimeout(timer);
        }
        this._timers.clear();
    }

    @api
    show({ title = '', message = '', variant = 'info' } = {}) {
        const normalizedVariant = VARIANT_CONFIG[variant] ? variant : 'info';
        const config = VARIANT_CONFIG[normalizedVariant];
        const id = `pf-toast-${++this._nextId}`;

        this.toasts = [
            ...this.toasts,
            {
                id,
                title,
                message,
                variant: normalizedVariant,
                themeClass: `slds-notify slds-notify_toast ${config.theme}`,
                iconContainerClass: `slds-icon_container ${config.iconContainer} slds-m-right_small slds-no-flex slds-align-top`,
                iconName: config.iconName
            }
        ];

        // eslint-disable-next-line @lwc/lwc/no-async-operation
        const timer = window.setTimeout(() => {
            this.dismiss(id);
        }, TOAST_DURATION_MS);
        this._timers.set(id, timer);
    }

    handleClose(event) {
        const id = event.currentTarget.dataset.id;
        this.dismiss(id);
    }

    dismiss(id) {
        const timer = this._timers.get(id);
        if (timer) {
            window.clearTimeout(timer);
            this._timers.delete(id);
        }
        this.toasts = this.toasts.filter((item) => item.id !== id);
    }
}
