"use strict";

const cgiPath = "/cgi-bin/bookmaker.cgi";
const moneyFormat = new Intl.NumberFormat("ru-RU", { style: "currency", currency: "RUB" });
const oddsFormat = new Intl.NumberFormat("ru-RU", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const dateFormat = new Intl.DateTimeFormat("ru-RU", {
    day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", timeZone: "Europe/Moscow",
});

const ui = Object.fromEntries([
    "balance", "filters", "events", "line-status", "refresh", "coupon", "selection-event",
    "selection-outcome", "bet-form", "amount", "stake-limit", "selected-odds", "payout",
    "submit-bet", "bet-status", "history-empty", "history-scroll", "history-body",
].map((id) => [id, document.getElementById(id)]));

let overview = null;
let sport = null;
let selection = null;
let pendingRequest = null;
let submitting = false;
let refreshing = false;

function element(tag, className, contents = "") {
    const node = document.createElement(tag);
    node.className = className;
    node.textContent = contents;
    return node;
}

function message(node, text, type = "") {
    node.className = type ? "message message--" + type : "message";
    node.textContent = text;
}

function eventName(event) {
    return event.homeTeam + " — " + event.awayTeam;
}

function outcomeName(event, outcome) {
    if (outcome.label === "П1") return "Победа команды «" + event.homeTeam + "»";
    if (outcome.label === "П2") return "Победа команды «" + event.awayTeam + "»";
    return outcome.label;
}

function renderFilters() {
    const sports = [...new Set(overview.events.map((event) => event.sport))];
    if (!sports.includes(sport)) sport = null;

    ui.filters.replaceChildren(...[null, ...sports].map((name) => {
        const button = element("button", "filter", name ?? "Все");
        button.type = "button";
        button.setAttribute("aria-pressed", String(sport === name));
        button.addEventListener("click", () => {
            sport = name;
            for (const filter of ui.filters.children) {
                filter.setAttribute("aria-pressed", String(filter === button));
            }
            renderEvents();
        });
        return button;
    }));
}

function updateOutcomeButtons() {
    for (const button of ui.events.querySelectorAll("button")) {
        button.setAttribute("aria-pressed", String(button.dataset.outcomeId === selection?.outcome.id));
        button.disabled = submitting || refreshing;
    }
}

function renderEvents() {
    const events = overview.events.filter((event) => sport === null || event.sport === sport);
    ui.events.replaceChildren();
    if (events.length === 0) {
        ui.events.append(element("p", "empty", "В линии пока нет матчей."));
        return;
    }

    for (const event of events) {
        const card = element("article", "match");
        const meta = element("div", "match__meta");
        const date = element("time", "match__date", dateFormat.format(new Date(event.startsAt)) + " мск");
        date.dateTime = event.startsAt;
        meta.append(element("p", "match__competition", event.sport + " · " + event.competition), date);

        const body = element("div", "match__body");
        body.append(element("h3", "match__teams", eventName(event)));
        if (!event.acceptingBets) {
            body.append(element("p", "match__closed", "Приём закрыт"));
        } else {
            const market = element("div", "match__market");
            for (const outcome of event.outcomes) {
                const button = element("button", "odds");
                const odds = oddsFormat.format(outcome.odds);
                button.type = "button";
                button.dataset.outcomeId = outcome.id;
                button.setAttribute("aria-label", outcomeName(event, outcome) + ", коэффициент " + odds);
                button.append(element("span", "", outcome.label), element("strong", "", odds));
                button.addEventListener("click", () => {
                    selection = { event, outcome };
                    message(ui["bet-status"], "");
                    renderSlip();
                    if (matchMedia("(max-width: 700px)").matches) {
                        ui.coupon.scrollIntoView({ block: "start" });
                    }
                });
                market.append(button);
            }
            body.append(market);
        }
        card.append(meta, body);
        ui.events.append(card);
    }
    updateOutcomeButtons();
}

function renderHistory() {
    ui["history-body"].replaceChildren(...overview.bets.map((bet) => {
        const row = element("tr", "");
        const cells = [
            "№ " + bet.id,
            bet.event + " · " + bet.outcome,
            oddsFormat.format(bet.odds),
            moneyFormat.format(bet.amount),
            dateFormat.format(new Date(bet.createdAt)),
        ];
        row.append(...cells.map((value) => element("td", "", value)));
        return row;
    }));
    const hasBets = overview.bets.length > 0;
    ui["history-empty"].textContent = "Здесь появятся принятые ставки.";
    ui["history-empty"].hidden = hasBets;
    ui["history-scroll"].hidden = !hasBets;
}

function minorUnits(decimal) {
    const [whole, fraction = ""] = decimal.split(".");
    return Number(whole) * 100 + Number(fraction.padEnd(2, "0"));
}

function validAmount() {
    const amount = ui.amount.value.trim().replace(",", ".");
    return /^[0-9]{1,10}(\.[0-9]{1,2})?$/.test(amount) && minorUnits(amount) > 0 ? amount : null;
}

function renderPayout() {
    const amount = validAmount();
    const withinLimit = selection && amount && minorUnits(amount) <= minorUnits(overview.account.maxStake);
    ui.payout.textContent = withinLimit
        ? moneyFormat.format(Math.round(minorUnits(amount) * minorUnits(selection.outcome.odds) / 100) / 100)
        : "—";
}

function renderSlip() {
    ui["selection-event"].textContent = selection ? eventName(selection.event) : "Исход не выбран";
    ui["selection-outcome"].textContent = selection
        ? outcomeName(selection.event, selection.outcome)
        : "Нажмите на коэффициент в линии.";
    ui["selected-odds"].textContent = selection ? oddsFormat.format(selection.outcome.odds) : "—";

    const canEdit = selection && !submitting && !refreshing;
    ui.amount.disabled = !canEdit;
    ui["submit-bet"].disabled = !canEdit;
    ui["submit-bet"].textContent = submitting ? "Отправляем…" : "Принять ставку";
    ui.refresh.disabled = refreshing || submitting;
    updateOutcomeButtons();
    renderPayout();
}

function getCgiUrl() {
    const host = (window.LAB3_CONFIG?.cgiHost ?? "").trim();
    if (!host) return cgiPath;

    const hasProtocol = host.includes("://");
    const bareIpv6 = !hasProtocol && !host.startsWith("[") && host.split(":").length > 2;
    const address = hasProtocol ? host : `http://${bareIpv6 ? `[${host}]` : host}`;
    const url = new URL(cgiPath, address);
    if (url.protocol !== "http:" && url.protocol !== "https:") {
        throw new Error("Укажите HTTP-адрес CGI.");
    }
    return url.href;
}

async function request(options) {
    const response = await fetch(getCgiUrl(), options);
    const payload = await response.json().catch(() => null);
    if (!response.ok || !payload) {
        const error = new Error(payload?.message ?? "Сервер вернул ошибку. Попробуйте ещё раз.");
        error.status = response.status;
        error.code = payload?.code;
        throw error;
    }
    return payload;
}

async function refreshOverview() {
    refreshing = true;
    renderSlip();
    try {
        overview = await request();
        if (selection) {
            const event = overview.events.find((item) => item.id === selection.event.id);
            const outcome = event?.outcomes.find((item) => item.id === selection.outcome.id);
            if (!event?.acceptingBets || !outcome || outcome.odds !== selection.outcome.odds) {
                selection = null;
                message(ui["bet-status"], "Линия обновилась. Выберите исход заново.");
            } else {
                selection = { event, outcome };
            }
        }
        ui.balance.textContent = moneyFormat.format(overview.account.balance);
        ui["stake-limit"].textContent = "Лимит на ставку — " + moneyFormat.format(overview.account.maxStake);
        renderFilters();
        renderEvents();
        renderHistory();
        message(ui["line-status"], "");
    } catch {
        message(ui["line-status"], "Не удалось обновить данные. Нажмите «Обновить».", "error");
        if (!overview) ui["history-empty"].textContent = "История недоступна.";
    } finally {
        refreshing = false;
        renderSlip();
    }
}

ui["bet-form"].addEventListener("submit", async (event) => {
    event.preventDefault();
    if (!selection || submitting || refreshing) return;

    const amount = validAmount();
    if (!amount) {
        message(ui["bet-status"], "Введите положительную сумму с точностью до копеек.", "error");
        ui.amount.focus();
        return;
    }

    const { id: outcomeId, odds } = selection.outcome;
    if (pendingRequest?.outcomeId !== outcomeId || pendingRequest.amount !== amount || pendingRequest.odds !== odds) {
        pendingRequest = { outcomeId, amount, odds, requestId: crypto.randomUUID() };
    }
    submitting = true;
    message(ui["bet-status"], "");
    renderSlip();

    try {
        const bet = await request({
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(pendingRequest),
        });
        selection = null;
        pendingRequest = null;
        ui.amount.value = "";
        message(ui["bet-status"], "Ставка № " + bet.betId + " принята.", "success");
        await refreshOverview();
    } catch (error) {
        if (error.status >= 400 && error.status < 500) {
            pendingRequest = null;
            message(ui["bet-status"], error.message, "error");
            if (["odds_changed", "market_closed", "outcome_not_found"].includes(error.code)) {
                selection = null;
                await refreshOverview();
            }
        } else {
            message(ui["bet-status"], "Результат не подтверждён. Повторите отправку, чтобы проверить заявку.", "error");
        }
    } finally {
        submitting = false;
        renderSlip();
    }
});

ui.amount.addEventListener("input", renderPayout);
ui.refresh.addEventListener("click", refreshOverview);
refreshOverview();
