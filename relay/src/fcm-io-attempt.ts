// SPDX-License-Identifier: MIT
/** Request-owned transport evidence. Never serialized or supplied by callers. */
export class FcmIoAttempt {
    messageDispatched = false;
    private messageResponseReceived = false;
    private readonly pending = new Set<symbol>();
    private readonly responses = new WeakMap<Response, symbol>();
    private finished = false;
    private readonly observers: (() => void)[] = [];
    private resolveSettlement!: () => void;
    readonly whenSettled = new Promise<void>((resolve) => {
        this.resolveSettlement = resolve;
    });
    begin(message: boolean): symbol {
        if (message) {
            this.messageDispatched = true;
            // A previous authentication refusal cannot settle a new dispatch.
            this.messageResponseReceived = false;
        }
        const ticket = Symbol();
        this.pending.add(ticket);
        return ticket;
    }
    received(ticket: symbol, response: Response, message: boolean): void {
        if (message)
            this.messageResponseReceived = true;
        this.responses.set(response, ticket);
    }
    responseSettled(response: Response): void {
        const ticket = this.responses.get(response);
        if (ticket === undefined)
            return;
        this.responses.delete(response);
        this.pending.delete(ticket);
        this.checkSettlement();
    }
    fetchRejected(ticket: symbol): void {
        this.pending.delete(ticket);
        this.checkSettlement();
    }
    finish(): void {
        this.finished = true;
        this.checkSettlement();
    }
    get settled(): boolean {
        // A rejected post-dispatch transport cannot prove the notification outcome.
        return this.pending.size === 0 &&
            (!this.messageDispatched || this.messageResponseReceived);
    }
    onSettled(observer: () => void): void {
        if (this.finished && this.settled)
            observer();
        else
            this.observers.push(observer);
    }
    private checkSettlement(): void {
        if (!this.finished || !this.settled)
            return;
        this.resolveSettlement();
        for (const observer of this.observers.splice(0))
            observer();
    }
}
