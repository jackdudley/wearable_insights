"""Telegram journal bot: nightly check-in (PLAN.md section C).

Long polling, so no public endpoint and nothing to host to develop.
"""
import datetime as dt
import logging
import os
from zoneinfo import ZoneInfo

import psycopg
from dotenv import load_dotenv
from telegram import InlineKeyboardButton, InlineKeyboardMarkup, Update
from telegram.ext import (Application, CallbackQueryHandler, CommandHandler,
                          ContextTypes, MessageHandler, filters)

load_dotenv()
TOKEN = os.environ["TELEGRAM_BOT_TOKEN"]
USER_ID = int(os.environ["TELEGRAM_ALLOWED_USER_ID"])
DSN = os.environ["DATABASE_URL"]
TZ = ZoneInfo(os.getenv("JOURNAL_TZ", "America/Chicago"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
logging.getLogger("httpx").setLevel(logging.WARNING)  # its request URLs carry the bot token
log = logging.getLogger("journal")


def today() -> dt.date:
    return dt.datetime.now(TZ).date()


# (field, prompt, [(label, value), ...], buttons_per_row). None field = special step.
STEPS = [
    ("caffeine_servings", "Caffeine today?",
     [("0", 0), ("1", 1), ("2", 2), ("3+", 3)], 4),
    ("caffeine_last", "Last one?",
     [("≤8", 8)] + [(str(h), h) for h in range(9, 19)] + [("19+", 19)], 4),
    ("alcohol_drinks", "Alcoholic drinks?",
     [("0", 0), ("1", 1), ("2", 2), ("3", 3), ("4", 4), ("5+", 5)], 6),
    ("am_sunlight", "Daylight outside within ~2 h of waking?",
     [("none", 0), ("<10 min", 1), ("10–30", 2), ("30+", 3)], 4),
    ("energy", "Energy today?", [(str(n), n) for n in range(1, 6)], 5),
    ("stress", "Stress today?", [(str(n), n) for n in range(1, 6)], 5),
    ("tags", "Anything notable?", None, 3),
    ("note", "Note? (send text, or /skip)", None, 1),
]

FIELDS = {s[0] for s in STEPS} - {"tags", "note"} | {"note"}


def query(sql, params=(), fetch=None):
    with psycopg.connect(DSN, autocommit=True) as conn, conn.cursor() as cur:
        cur.execute(sql, params)
        if fetch == "one":
            return cur.fetchone()
        if fetch == "all":
            return cur.fetchall()


def set_field(day: dt.date, field: str, value):
    assert field in FIELDS, field  # never interpolate an unvetted name
    # CHECK (caffeine_servings > 0 OR caffeine_last IS NULL) fires per statement, so
    # dropping caffeine to 0 has to clear the hour in the same write, not afterwards.
    also = ", caffeine_last = NULL" if field == "caffeine_servings" and value == 0 else ""
    query(
        f"INSERT INTO core.journal_day (day, {field}) VALUES (%s, %s) "
        f"ON CONFLICT (day) DO UPDATE SET {field} = EXCLUDED.{field}{also}, updated_at = now()",
        (day, value))


def get_day(day: dt.date):
    return query("SELECT caffeine_servings, completed_at FROM core.journal_day WHERE day = %s",
                 (day,), fetch="one")


def selected_tags(day: dt.date):
    return {r[0] for r in query("SELECT tag FROM core.journal_tag WHERE day = %s", (day,), fetch="all")}


def step_applies(idx: int, day: dt.date) -> bool:
    if STEPS[idx][0] != "caffeine_last":
        return True
    row = get_day(day)
    return bool(row and row[0])


def render(idx: int, day: dt.date):
    """(text, keyboard) for a step, or (summary, None) when the flow is done."""
    while idx < len(STEPS) and not step_applies(idx, day):
        idx += 1
    if idx >= len(STEPS):
        return summary(day), None

    field, prompt, choices, per_row = STEPS[idx]
    header = f"*{day:%a %d %b}*\n{prompt}"

    if field == "tags":
        chosen = selected_tags(day)
        vocab = query("SELECT tag, description FROM core.tag_vocab ORDER BY tag", fetch="all")
        choices = [(("✓ " if t in chosen else "") + t.replace("_", " "), t) for t, _ in vocab]
        buttons = [InlineKeyboardButton(lbl, callback_data=f"t|{day}|{idx}|{val}") for lbl, val in choices]
        rows = [buttons[i:i + per_row] for i in range(0, len(buttons), per_row)]
        rows.append([InlineKeyboardButton("Done", callback_data=f"q|{day}|{idx}|_next")])
        return header, InlineKeyboardMarkup(rows)

    if field == "note":
        return header, InlineKeyboardMarkup(
            [[InlineKeyboardButton("skip", callback_data=f"q|{day}|{idx}|_next")]])

    buttons = [InlineKeyboardButton(lbl, callback_data=f"q|{day}|{idx}|{val}") for lbl, val in choices]
    rows = [buttons[i:i + per_row] for i in range(0, len(buttons), per_row)]
    return header, InlineKeyboardMarkup(rows)


def summary(day: dt.date) -> str:
    query("UPDATE core.journal_day SET completed_at = now() WHERE day = %s AND completed_at IS NULL", (day,))
    r = query("SELECT caffeine_servings, caffeine_last, alcohol_drinks, am_sunlight, energy, stress, note "
              "FROM core.journal_day WHERE day = %s", (day,), fetch="one")
    caf, caf_last, alc, sun, energy, stress, note = r
    parts = [f"caffeine {caf}" + (f" (last {caf_last:%H:%M})" if caf_last else ""),
             f"alcohol {alc}", f"AM light {sun}", f"energy {energy}", f"stress {stress}"]
    tags = ", ".join(sorted(selected_tags(day)))
    text = f"*{day:%a %d %b}* logged ✓\n" + " · ".join(str(p) for p in parts)
    if tags:
        text += f"\ntags: {tags}"
    if note:
        text += f"\nnote: {note}"
    return text


async def send_checkin(bot, day: dt.date, chat_id: int):
    query("INSERT INTO core.journal_day (day, prompted_at) VALUES (%s, now()) "
          "ON CONFLICT (day) DO UPDATE SET prompted_at = coalesce(core.journal_day.prompted_at, now())", (day,))
    text, kb = render(0, day)
    await bot.send_message(chat_id, text, reply_markup=kb, parse_mode="Markdown")


async def on_button(update: Update, context: ContextTypes.DEFAULT_TYPE):
    q = update.callback_query
    await q.answer()
    kind, day_s, idx_s, value = q.data.split("|", 3)
    day, idx = dt.date.fromisoformat(day_s), int(idx_s)

    if kind == "t":  # toggle a tag, stay on this step
        if value in selected_tags(day):
            query("DELETE FROM core.journal_tag WHERE day = %s AND tag = %s", (day, value))
        else:
            query("INSERT INTO core.journal_tag (day, tag) VALUES (%s, %s)", (day, value))
    elif value != "_next":
        field = STEPS[idx][0]
        set_field(day, field, dt.time(int(value)) if field == "caffeine_last" else int(value))
        idx += 1
    else:
        idx += 1

    if idx < len(STEPS) and STEPS[idx][0] == "note":
        context.user_data["awaiting_note"] = day

    text, kb = render(idx, day)
    await q.edit_message_text(text, reply_markup=kb, parse_mode="Markdown")


async def on_text(update: Update, context: ContextTypes.DEFAULT_TYPE):
    day = context.user_data.pop("awaiting_note", None) or today()
    set_field(day, "note", update.message.text)
    await update.message.reply_text(summary(day), parse_mode="Markdown")


async def cmd_checkin(update: Update, context: ContextTypes.DEFAULT_TYPE):
    await send_checkin(context.bot, today(), update.effective_chat.id)


async def cmd_edit(update: Update, context: ContextTypes.DEFAULT_TYPE):
    try:
        day = dt.date.fromisoformat(context.args[0])
    except (IndexError, ValueError):
        await update.message.reply_text("usage: /edit YYYY-MM-DD")
        return
    # ponytail: no "editable until noon next day" window; it's your own data.
    await send_checkin(context.bot, day, update.effective_chat.id)


async def cmd_note(update: Update, context: ContextTypes.DEFAULT_TYPE):
    text = " ".join(context.args)
    if not text:
        await update.message.reply_text("usage: /note <text>")
        return
    query("INSERT INTO core.journal_day (day, note) VALUES (%s, %s) ON CONFLICT (day) DO UPDATE "
          "SET note = concat_ws(E'\\n', core.journal_day.note, EXCLUDED.note), updated_at = now()",
          (today(), text))
    await update.message.reply_text("noted ✓")


async def cmd_skip(update: Update, context: ContextTypes.DEFAULT_TYPE):
    day = context.user_data.pop("awaiting_note", None) or today()
    await update.message.reply_text(summary(day), parse_mode="Markdown")


async def job_evening(context: ContextTypes.DEFAULT_TYPE):
    await send_checkin(context.bot, today(), USER_ID)


async def job_reminder(context: ContextTypes.DEFAULT_TYPE):
    day = today() - dt.timedelta(days=1)
    row = get_day(day)
    if not row or row[1] is None:
        await context.bot.send_message(USER_ID, "Yesterday's check-in is unfinished:")
        await send_checkin(context.bot, day, USER_ID)


def main():
    app = Application.builder().token(TOKEN).build()
    only_me = filters.User(USER_ID)  # bots are publicly discoverable; ignore everyone else
    app.add_handler(CommandHandler("checkin", cmd_checkin, filters=only_me))
    app.add_handler(CommandHandler("edit", cmd_edit, filters=only_me))
    app.add_handler(CommandHandler("note", cmd_note, filters=only_me))
    app.add_handler(CommandHandler("skip", cmd_skip, filters=only_me))
    app.add_handler(CallbackQueryHandler(on_button))
    app.add_handler(MessageHandler(filters.TEXT & ~filters.COMMAND & only_me, on_text))
    app.job_queue.run_daily(job_evening, dt.time(21, 30, tzinfo=TZ))
    app.job_queue.run_daily(job_reminder, dt.time(9, 0, tzinfo=TZ))
    log.info("polling")
    app.run_polling()


if __name__ == "__main__":
    main()
