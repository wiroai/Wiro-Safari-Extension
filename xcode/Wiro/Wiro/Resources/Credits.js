// The purchase window. CreditsWindowController.swift calls render() with what
// to show each time it changes; a button posts its action back to it.

function post(action, productId) {
    webkit.messageHandlers.credits.postMessage(productId ? { action, productId } : { action });
}

function make(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
}

function line(id, text) {
    const node = document.getElementById(id);
    node.textContent = text || '';
    node.hidden = !text;
    return node;
}

function row(item, page) {
    const li = make('li', 'row');
    const text = make('div', 'text');
    text.append(make('div', 'title', item.title));
    if (item.detail) text.append(make('div', 'detail', item.detail));
    li.append(text);

    if (item.current) {
        li.append(make('span', 'current', 'Current plan'));
        return li;
    }
    const button = make('button', 'price');
    button.dataset.action = 'buy';
    button.dataset.product = item.productId;
    button.disabled = page.busy || Boolean(item.disabled);
    button.setAttribute('aria-label', item.label || item.title);
    if (page.buying === item.productId) {
        button.append(make('span', 'spinner'));
    } else {
        button.textContent = item.price;
    }
    li.append(button);
    return li;
}

function section(id, items, page) {
    const node = document.getElementById(id);
    node.querySelector('.rows').replaceChildren(...items.map((item) => row(item, page)));
    node.hidden = items.length === 0;
    return node;
}

function render(page) {
    line('balance', page.balance);
    line('hint', page.hint);
    document.getElementById('open-safari').hidden = page.offer;

    const status = document.getElementById('status');
    status.hidden = !page.status;
    if (page.status) {
        status.dataset.tone = page.status.tone;
        status.querySelector('.text').textContent = page.status.text;
    }
    const retry = document.getElementById('retry');
    retry.hidden = !page.retry;
    retry.disabled = page.busy;

    const plans = page.plans || [];
    section('plans', plans, page).hidden = plans.length === 0 && !page.plan;
    line('plan-state', page.plan && page.plan.text).dataset.problem = page.plan && page.plan.problem ? 'true' : 'false';
    line('plan-note', page.planNote);
    line('extras-later', page.extrasLater);

    section('packs', page.packs || [], page);

    document.querySelector('[data-action="restore"]').disabled = page.busy;
}

document.addEventListener('click', (event) => {
    const button = event.target.closest('button[data-action]');
    if (!button || button.disabled) return;
    post(button.dataset.action, button.dataset.product);
});
