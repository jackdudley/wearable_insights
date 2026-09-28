"""Walks the check-in flow against the real DB, no Telegram. Run: python tests/test_journal_flow.py"""
import datetime as dt
import os
import sys

os.environ.setdefault("TELEGRAM_BOT_TOKEN", "x")
os.environ.setdefault("TELEGRAM_ALLOWED_USER_ID", "1")
os.environ.setdefault("DATABASE_URL", "postgresql://myuser:mypassword@localhost:5432/mydb")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app", "journal"))
import bot  # noqa: E402

DAY = dt.date(1999, 1, 1)  # sentinel, cleaned up below
bot.query("DELETE FROM core.journal_day WHERE day = %s", (DAY,))

# caffeine 0 -> the caffeine_last step is skipped
bot.set_field(DAY, "caffeine_servings", 0)
assert not bot.step_applies(1, DAY)
_, kb = bot.render(1, DAY)
assert "Alcoholic" in bot.render(1, DAY)[0], bot.render(1, DAY)[0]

# caffeine 2 -> it applies, and the hour grid is offered
bot.set_field(DAY, "caffeine_servings", 2)
assert bot.step_applies(1, DAY)
bot.set_field(DAY, "caffeine_last", dt.time(14))

# dropping back to 0 must clear caffeine_last or the CHECK constraint fires
bot.set_field(DAY, "caffeine_servings", 0)
assert bot.query("SELECT caffeine_last FROM core.journal_day WHERE day=%s", (DAY,), fetch="one")[0] is None

# tags toggle on and off
bot.query("INSERT INTO core.journal_tag (day, tag) VALUES (%s,'sick')", (DAY,))
assert bot.selected_tags(DAY) == {"sick"}
bot.query("DELETE FROM core.journal_tag WHERE day=%s AND tag='sick'", (DAY,))
assert bot.selected_tags(DAY) == set()

# a skipped question stays NULL, never 0
assert bot.query("SELECT energy FROM core.journal_day WHERE day=%s", (DAY,), fetch="one")[0] is None

# finishing sets completed_at exactly once
for f, v in [("caffeine_servings", 2), ("caffeine_last", dt.time(9)), ("alcohol_drinks", 1),
             ("am_sunlight", 3), ("energy", 4), ("stress", 2)]:
    bot.set_field(DAY, f, v)
text, kb = bot.render(len(bot.STEPS), DAY)
assert kb is None and "logged" in text, text
first = bot.get_day(DAY)[1]
bot.summary(DAY)
assert bot.get_day(DAY)[1] == first, "completed_at moved on a re-render"

bot.query("DELETE FROM core.journal_day WHERE day = %s", (DAY,))
print("ok")
