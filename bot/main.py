import asyncio
import html
import logging
import os
import sys
import time
from datetime import datetime
import httpx
import uuid
from aiogram import Bot, Dispatcher, F, types
from aiogram.enums import ParseMode
from aiogram.filters import CommandStart, CommandObject, Command
from aiogram.types import InlineKeyboardButton, FSInputFile, URLInputFile, InputMediaPhoto, InlineQuery, InlineQueryResultArticle, InputTextMessageContent
from aiogram.utils.keyboard import InlineKeyboardBuilder

# ==============================================================================
# LOGGING & CONFIGURATION
# ==============================================================================

LOG_FORMAT = "[%(asctime)s][%(levelname)s][%(name)s] %(message)s"
logging.basicConfig(level=logging.INFO, format=LOG_FORMAT, datefmt="%Y-%m-%d %H:%M:%S")
logger = logging.getLogger("scampolo.bot")

logging.getLogger("aiogram").setLevel(logging.WARNING)
logging.getLogger("httpx").setLevel(logging.WARNING)

BOT_TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "9057540114:AAEw932UORuqU6UTc8M40yYWiKwY6d8pZ5E")
BACKEND_API_URL = os.getenv("BACKEND_API_URL", "http://localhost:8082")
PUBLIC_CHANNEL_URL = "https://t.me/scampolo_radar"

bot = Bot(token=BOT_TOKEN)
dp = Dispatcher()

USER_FAVORITES = set()


# ==============================================================================
# 1. BACKEND API CLIENT
# ==============================================================================

async def fetch_listing_from_backend(listing_id: str) -> dict | None:
    endpoint = f"{BACKEND_API_URL}/fabric-listing/{listing_id}"
    t_start = time.perf_counter()
    try:
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(endpoint)
            ms = (time.perf_counter() - t_start) * 1000
            if resp.status_code == 200:
                logger.info(f"✔ Fetched [{listing_id}] from backend ({ms:.1f}ms)")
                return resp.json()
            else:
                logger.warning(f"⚠ Backend returned HTTP {resp.status_code} for [{listing_id}]")
                return None
    except Exception as e:
        logger.error(f"✖ Failed to query backend for [{listing_id}]: {e}")
        return None


# ==============================================================================
# 2. LOCAL FILE / REMOTE URL RESOLVER
# ==============================================================================

def resolve_photo_input(img_data: dict | str) -> FSInputFile | URLInputFile | None:
    """Tries to use the local enhanced file first; falls back to remote URL."""
    if isinstance(img_data, dict):
        local_path = img_data.get("localPath")
        remote_url = img_data.get("remoteUrl")

        # 1. Check local disk mount (/data/images/...)
        if local_path and os.path.exists(local_path):
            return FSInputFile(local_path)
        # 2. Fallback to remote URL
        if remote_url:
            return URLInputFile(remote_url)

    elif isinstance(img_data, str):
        if os.path.exists(img_data):
            return FSInputFile(img_data)
        if img_data.startswith("http"):
            return URLInputFile(img_data)

    return None


# ==============================================================================
# 3. SCREEN BUILDERS (MATCHING YOUR SKETCH)
# ==============================================================================

def format_date(iso_str: str | None) -> str:
    if not iso_str:
        return "не указано"
    try:
        dt = datetime.fromisoformat(iso_str.replace("Z", "+00:00"))
        return dt.strftime("%d.%m.%Y в %H:%M")
    except Exception:
        return iso_str


def build_screen_1(item: dict, listing_id: str, is_fav: bool = False) -> tuple[str, types.InlineKeyboardMarkup]:
    """SCREEN 1: Overview Card"""
    title = html.escape(item.get("title", "Отрез ткани"))
    price = f"{item.get('price', 0):,} ₽".replace(",", " ")
    pub_date = format_date(item.get("publishedAt"))

    text = (
        f"🧵 <b>{title}</b>\n\n"
        f"💰 <b>Цена:</b> {price}\n"
        f"🕒 <b>Опубликовано:</b> {pub_date}"
    )

    kb = InlineKeyboardBuilder()
    
    # Button 1: [ Info ]
    kb.button(text="ℹ️ Описание", callback_data=f"info:{listing_id}")
    
    # Button 2: [ Images ] (Only shown if photos exist!)
    images = item.get("images", [])
    if images:
        kb.button(text=f"🖼 Фотографии ({len(images)})", callback_data=f"img:{listing_id}:0")
        
    # Button 3: [ To seller's page ]
    kb.button(text="🔗 На страницу продавца", url=item.get("originalUrl", "https://avito.ru"))
    
    # Button 4: [ Bookmark ]
    fav_icon = "⭐ В закладках" if is_fav else "☆ В закладки"
    kb.button(text=fav_icon, callback_data=f"fav:{listing_id}")

    kb.adjust(1)
    return text, kb.as_markup()


def build_screen_2(item: dict, listing_id: str) -> tuple[str, types.InlineKeyboardMarkup]:
    """SCREEN 2: Full Description"""
    raw_desc = item.get("description", "").strip()
    desc_text = html.escape(raw_desc[:3800]) if raw_desc else "<i>Описание продавца отсутствует.</i>"

    text = f"📝 <b>Описание:</b>\n\n{desc_text}"

    kb = InlineKeyboardBuilder()
    kb.button(text="⬅️ Назад к карточке", callback_data=f"card:{listing_id}")
    kb.button(text="🔗 На страницу продавца", url=item.get("originalUrl", "https://avito.ru"))
    kb.adjust(1)
    return text, kb.as_markup()


def build_carousel_markup(listing_id: str, current_idx: int, total_count: int) -> types.InlineKeyboardMarkup:
    """SCREEN 3: Photo Carousel Controls [ ◀️ ] [ 1 / N ] [ ▶️ ] + [ Back ]"""
    kb = InlineKeyboardBuilder()
    
    if total_count > 1:
        prev_idx = (current_idx - 1) % total_count
        next_idx = (current_idx + 1) % total_count
        kb.button(text="◀️", callback_data=f"img:{listing_id}:{prev_idx}")
        kb.button(text=f"{current_idx + 1} / {total_count}", callback_data="noop")
        kb.button(text="▶️", callback_data=f"img:{listing_id}:{next_idx}")

    # Add the back button BEFORE calling adjust()
    kb.button(text="⬅️ Назад к карточке", callback_data=f"card:{listing_id}")

    # Arrange into 3 buttons on row 1 and 1 button on row 2 (or just 1 if total_count <= 1)
    if total_count > 1:
        kb.adjust(3, 1)
    else:
        kb.adjust(1)

    return kb.as_markup()


# ==============================================================================
# HISTORY API HELPERS
# ==============================================================================

async def record_user_history(user_id: int, listing_id: str):
    """Bumps or adds the listing in user's history."""
    url = f"{BACKEND_API_URL}/user/{user_id}/history/{listing_id}"
    try:
        async with httpx.AsyncClient(timeout=5.0) as client:
            await client.post(url)
    except Exception as e:
        logger.error(f"Failed to record history: {e}")

async def fetch_user_history(user_id: int, limit: int = 10) -> list[dict]:
    """Fetches up to 10 recent unique listings."""
    url = f"{BACKEND_API_URL}/user/{user_id}/history?limit={limit}"
    try:
        async with httpx.AsyncClient(timeout=5.0) as client:
            resp = await client.get(url)
            if resp.status_code == 200:
                return resp.json()
            return []
    except Exception as e:
        logger.error(f"Failed to fetch history: {e}")
        return []


# ==============================================================================
# 4. HANDLERS
# ==============================================================================

@dp.message(CommandStart())
async def cmd_start(message: types.Message, command: CommandObject):
    user = message.from_user
    listing_id = command.args
    user_str = f"User [{user.id}|@{user.username or 'no_name'}]"

    if not listing_id:
        kb = InlineKeyboardBuilder()
        kb.button(text="📢 Перейти в канал Scampolo", url=PUBLIC_CHANNEL_URL)
        await message.answer(
            "👋 <b>Добро пожаловать в Scampolo Bot!</b>\n\n"
            "Нажимайте <b>«🧵 Подробнее и все фото»</b> под любым постом в канале, "
            "чтобы просматривать описание и галерею фотографий.",
            parse_mode=ParseMode.HTML,
            reply_markup=kb.as_markup()
        )
        return

    # Deep-link opened: Record view in history asynchronously
    asyncio.create_task(record_user_history(user.id, listing_id))

    logger.info(f"{user_str} opened deep-link for: [{listing_id}]")
    item = await fetch_listing_from_backend(listing_id)
    if not item:
        await message.answer("⚠ <b>Объявление не найдено или снято с публикации.</b>", parse_mode=ParseMode.HTML)
        return

    is_fav = (user.id, listing_id) in USER_FAVORITES
    text, markup = build_screen_1(item, listing_id, is_fav=is_fav)
    await message.answer(text, parse_mode=ParseMode.HTML, reply_markup=markup)


# Description Screen Toggle
@dp.callback_query(F.data.startswith("info:"))
async def on_click_info(callback: types.CallbackQuery):
    listing_id = callback.data.split(":", 1)[1]
    item = await fetch_listing_from_backend(listing_id)
    if not item:
        await callback.answer("Объявление не найдено.", show_alert=True)
        return

    await callback.answer()
    text, markup = build_screen_2(item, listing_id)
    await callback.message.edit_text(text, parse_mode=ParseMode.HTML, reply_markup=markup)


# Photo Carousel Handler [ 🖼 Фотографии ] / [ ◀️ ] / [ ▶️ ]
@dp.callback_query(F.data.startswith("img:"))
async def on_click_images(callback: types.CallbackQuery):
    _, listing_id, idx_str = callback.data.split(":")
    idx = int(idx_str)

    item = await fetch_listing_from_backend(listing_id)
    if not item or not item.get("images"):
        await callback.answer("У этого товара нет фотографий.", show_alert=True)
        return

    images = item["images"]
    total = len(images)
    idx = idx % total

    photo_input = resolve_photo_input(images[idx])
    if not photo_input:
        await callback.answer("Не удалось загрузить фото.", show_alert=True)
        return

    caption = f"📸 <b>Фото {idx + 1} из {total}</b>\n🧵 <i>{html.escape(item.get('title', ''))}</i>"
    markup = build_carousel_markup(listing_id, idx, total)

    await callback.answer()

    # If already viewing photos -> Edit media smoothly in-place (no flicker!)
    if callback.message.photo:
        media = InputMediaPhoto(media=photo_input, caption=caption, parse_mode=ParseMode.HTML)
        try:
            await callback.message.edit_media(media=media, reply_markup=markup)
        except Exception:
            pass
    # If coming from text overview card -> Delete text message, send photo message
    else:
        chat_id = callback.message.chat.id
        await callback.message.delete()
        await bot.send_photo(chat_id=chat_id, photo=photo_input, caption=caption, parse_mode=ParseMode.HTML, reply_markup=markup)


# Return to Screen 1 [ ⬅️ Назад к карточке ]
@dp.callback_query(F.data.startswith("card:"))
async def on_return_to_card(callback: types.CallbackQuery):
    listing_id = callback.data.split(":", 1)[1]
    item = await fetch_listing_from_backend(listing_id)
    if not item:
        await callback.answer("Объявление не найдено.", show_alert=True)
        return

    await callback.answer()
    chat_id = callback.message.chat.id
    is_fav = (callback.from_user.id, listing_id) in USER_FAVORITES
    text, markup = build_screen_1(item, listing_id, is_fav=is_fav)

    # If returning from Photo View -> Delete photo, send text message
    if callback.message.photo:
        await callback.message.delete()
        await bot.send_message(chat_id=chat_id, text=text, parse_mode=ParseMode.HTML, reply_markup=markup)
    # If returning from Description View -> Edit text in-place
    else:
        await callback.message.edit_text(text, parse_mode=ParseMode.HTML, reply_markup=markup)


# Bookmark Toggle [ ☆ В закладки ]
@dp.callback_query(F.data.startswith("fav:"))
async def on_click_fav(callback: types.CallbackQuery):
    listing_id = callback.data.split(":", 1)[1]
    user_key = (callback.from_user.id, listing_id)

    if user_key in USER_FAVORITES:
        USER_FAVORITES.remove(user_key)
        await callback.answer("Удалено из закладок")
    else:
        USER_FAVORITES.add(user_key)
        await callback.answer("Добавлено в закладки! ⭐")

    item = await fetch_listing_from_backend(listing_id)
    if item and not callback.message.photo:
        is_fav = user_key in USER_FAVORITES
        _, markup = build_screen_1(item, listing_id, is_fav=is_fav)
        await callback.message.edit_reply_markup(reply_markup=markup)

@dp.callback_query(F.data == "noop")
async def on_noop(callback: types.CallbackQuery):
    await callback.answer()

# 2. Command /history or Callback "show_history" (Matches Your Sketch!)
@dp.message(F.text == "/history")
@dp.callback_query(F.data == "show_history")
async def show_history_handler(event: types.Message | types.CallbackQuery):
    user_id = event.from_user.id
    history_items = await fetch_user_history(user_id, limit=10)

    if not history_items:
        text = "📜 <b>Ваша история пуста.</b>\n\nОткрывайте ткани из канала @scampolo_radar, и они появятся здесь!"
        if isinstance(event, types.CallbackQuery):
            await event.answer()
            await event.message.answer(text, parse_mode=ParseMode.HTML)
        else:
            await event.answer(text, parse_mode=ParseMode.HTML)
        return

    # Build vertical button list matching your sketch
    kb = InlineKeyboardBuilder()
    for it in history_items:
        l_id = it.get("hrListingId")
        t_short = html.escape(it.get("hrTitle", "Отрез"))[:35]
        price_str = f"{it.get('hrPrice', 0):,} ₽".replace(",", " ")
        btn_text = f"🧵 {t_short}... ({price_str})"
        
        # Clicking button opens that specific listing's Screen 1!
        kb.button(text=btn_text, callback_data=f"card:{l_id}")

    kb.adjust(1) # 1 button per row

    text = "📜 <b>Недавно просмотренные ткани (до 10 шт):</b>"
    
    if isinstance(event, types.CallbackQuery):
        await event.answer()
        await event.message.answer(text, parse_mode=ParseMode.HTML, reply_markup=kb.as_markup())
    else:
        await event.answer(text, parse_mode=ParseMode.HTML, reply_markup=kb.as_markup())


# Cache to store query strings (prevents exceeding Telegram's 64-byte callback limit)
# { "q_hash": "пальтовая двухсторонняя шерсть" }
SEARCH_QUERY_CACHE: dict[str, str] = {}

# Items shown per page (5 is optimal for mobile Telegram screens)
ITEMS_PER_PAGE = 5


# ==============================================================================
# 1. API CLIENT (WITH PAGE & LIMIT)
# ==============================================================================

async def search_listings_paginated(query_str: str, page: int = 1, limit: int = ITEMS_PER_PAGE) -> dict:
    """Queries Haskell API with page and limit."""
    endpoint = f"{BACKEND_API_URL}/fabric-listings/search"
    params = {"query": query_str, "page": page, "limit": limit}
    try:
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(endpoint, params=params)
            if resp.status_code == 200:
                return resp.json()
            return {"items": [], "totalCount": 0, "currentPage": 1, "totalPages": 0}
    except Exception as e:
        logger.error(f"✖ Search API error: {e}")
        return {"items": [], "totalCount": 0, "currentPage": 1, "totalPages": 0}



# ==============================================================================
# 2. PAGINATED SEARCH KEYBOARD BUILDER
# ==============================================================================

def build_search_results_page(data: dict, q_id: str, query_text: str) -> tuple[str, types.InlineKeyboardMarkup]:
    items = data.get("items", [])
    total = data.get("totalCount", 0)
    current_page = data.get("currentPage", 1)
    total_pages = data.get("totalPages", 1)

    kb = InlineKeyboardBuilder()

    # 1. Add fabric item buttons (clicking opens Screen 1)
    for it in items:
        l_id = it.get("id") or it.get("srListingId")
        t_short = html.escape(it.get("srTitle", "Отрез"))[:32]
        price_str = f"{it.get('srPrice', 0):,} ₽".replace(",", " ")
        btn_text = f"🧵 {t_short}... ({price_str})"
        kb.button(text=btn_text, callback_data=f"card:{l_id}")

    kb.adjust(1) # 1 item per row

    # 2. Add Pagination Controls Row [ ◀️ ] [ Page ] [ ▶️ ]
    if total_pages > 1:
        nav_buttons = []
        
        # Previous Page Button
        if current_page > 1:
            nav_buttons.append(InlineKeyboardButton(text="◀️ Назад", callback_data=f"spg:{q_id}:{current_page - 1}"))
        else:
            nav_buttons.append(InlineKeyboardButton(text="⏹", callback_data="noop"))

        # Current Page Indicator
        nav_buttons.append(InlineKeyboardButton(text=f"{current_page} / {total_pages}", callback_data="noop"))

        # Next Page Button
        if current_page < total_pages:
            nav_buttons.append(InlineKeyboardButton(text="Вперед ▶️", callback_data=f"spg:{q_id}:{current_page + 1}"))
        else:
            nav_buttons.append(InlineKeyboardButton(text="⏹", callback_data="noop"))

        kb.row(*nav_buttons)

    text = (
        f"🔍 <b>Результаты поиска по запросу «{html.escape(query_text)}»:</b>\n"
        f"Найдено: <b>{total}</b> тканей (страница {current_page} из {total_pages})\n\n"
        f"<i>Нажмите на ткань, чтобы открыть карточку:</i>"
    )

    return text, kb.as_markup()



# ==============================================================================
# 3. HANDLERS
# ==============================================================================

# Command: /search <keywords>
@dp.message(Command("search"))
async def cmd_search(message: types.Message, command: CommandObject):
    query_text = command.args

    if not query_text or not query_text.strip():
        await message.answer(
            "🔍 <b>Поиск по базе Scampolo:</b>\n\n"
            "Напишите запрос после команды, например:\n"
            "• <code>/search кашемир</code>\n"
            "• <code>/search альпака дабл</code>\n"
            "• <code>/search шелк etro</code>",
            parse_mode=ParseMode.HTML
        )
        return

    query_clean = query_text.strip()
    data = await search_listings_paginated(query_clean, page=1, limit=ITEMS_PER_PAGE)

    if not data.get("items"):
        await message.answer(
            f"🔍 По запросу «<b>{html.escape(query_clean)}</b>» ничего не найдено.\n"
            "Попробуйте изменить запрос.",
            parse_mode=ParseMode.HTML
        )
        return

    # Generate short 6-char ID for cache (keeps callback_data under 64 bytes)
    q_id = uuid.uuid4().hex[:6]
    SEARCH_QUERY_CACHE[q_id] = query_clean

    text, markup = build_search_results_page(data, q_id, query_clean)
    await message.answer(text, parse_mode=ParseMode.HTML, reply_markup=markup)


# Pagination Callback: [ ◀️ Назад ] / [ Вперед ▶️ ]
@dp.callback_query(F.data.startswith("spg:"))
async def on_search_page_change(callback: types.CallbackQuery):
    _, q_id, page_str = callback.data.split(":")
    target_page = int(page_str)

    query_clean = SEARCH_QUERY_CACHE.get(q_id)
    if not query_clean:
        await callback.answer("Сессия поиска устарела. Начните новый /search", show_alert=True)
        return

    await callback.answer()

    # Fetch requested page from backend
    data = await search_listings_paginated(query_clean, page=target_page, limit=ITEMS_PER_PAGE)
    text, markup = build_search_results_page(data, q_id, query_clean)

    # Smooth in-place update
    await callback.message.edit_text(text, parse_mode=ParseMode.HTML, reply_markup=markup)


# ==============================================================================
# MODE 2: INLINE SEARCH (WITH NATIVE TELEGRAM INFINITE SCROLL)
# ==============================================================================

@dp.inline_query()
async def inline_search(inline_query: InlineQuery):
    raw_query = inline_query.query.strip()
    # Default search term if user just typed "@scampolo_bot "
    search_term = raw_query if raw_query else "ткань"
    
    # 1. Parse current page from Telegram's native offset (starts at 1)
    current_page = int(inline_query.offset) if inline_query.offset else 1
    page_size = 10

    # 2. Query backend using the new paginated API client
    data = await search_listings_paginated(search_term, page=current_page, limit=page_size)
    
    # Fix: Extract items from dictionary payload
    items = data.get("items", [])
    total_pages = data.get("totalPages", 1)

    articles = []
    for it in items:
        l_id = it.get("id") or it.get("srListingId")
        title = it.get("srTitle", "Отрез ткани")
        price_val = it.get("srPrice", 0)
        price_str = f"{price_val:,} ₽".replace(",", " ")
        raw_desc = it.get("srDescription", "")[:120]
        original_url = it.get("srOriginalUrl", "https://avito.ru")
        deep_link = f"https://t.me/scampolo_bot?start={l_id}"

        # A. Message text sent to the chat when user taps an item
        input_content = InputTextMessageContent(
            message_text=(
                f"🧵 <b>{html.escape(title)}</b>\n\n"
                f"💰 <b>Цена:</b> {price_str}\n"
                f"📝 <i>{html.escape(raw_desc)}...</i>\n\n"
                f"🔗 <a href='{deep_link}'>Подробнее в Scampolo Bot</a>"
            ),
            parse_mode=ParseMode.HTML
        )

        # B. Interactive buttons under the shared message
        kb = InlineKeyboardBuilder()
        kb.button(text="🧵 Открыть в боте", url=deep_link)
        kb.button(text="🔗 К продавцу", url=original_url)

        # C. Extract thumbnail safely (handles both object and string formats)
        thumb_url = None
        imgs = it.get("images", [])
        if imgs:
            if isinstance(imgs[0], dict):
                thumb_url = imgs[0].get("remoteUrl")
            elif isinstance(imgs[0], str):
                thumb_url = imgs[0]

        # D. The clickable card in Telegram's popup tray
        article = InlineQueryResultArticle(
            id=f"{l_id}_{current_page}",
            title=f"{title} — {price_str}",
            description=f"{price_str} • {raw_desc}",
            thumbnail_url=thumb_url,
            input_message_content=input_content,
            reply_markup=kb.as_markup()
        )
        articles.append(article)

    # 3. Calculate next_offset for Telegram's Infinite Scroll!
    # If more pages exist, pass the next page number; otherwise pass empty string
    next_offset_str = str(current_page + 1) if current_page < total_pages else ""

    await inline_query.answer(
        articles,
        next_offset=next_offset_str,  # 👈 Telegram automatically requests more items as you scroll!
        cache_time=15,
        is_personal=True
    )



# ==============================================================================
# MAIN ENTRY POINT
# ==============================================================================

async def main():
    logger.info("==========================================================")
    logger.info("🚀 Starting Scampolo Telegram Bot Service")
    logger.info(f"Target Backend API: {BACKEND_API_URL}")
    logger.info(f"Bot Token Prefix:   {BOT_TOKEN[:10]}...")
    logger.info("==========================================================")

    # Clean out any webhook or stale queue backlog
    try:
        await bot.delete_webhook(drop_pending_updates=True)
        logger.info("✔ Webhook cleared, starting Long Polling loop...")
        await dp.start_polling(bot)
    except Exception as e:
        logger.critical(f"🚨 Fatal error during bot startup: {e}", exc_info=True)
    finally:
        logger.info("🛑 Scampolo Telegram Bot stopped.")

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except (KeyboardInterrupt, SystemExit):
        logger.info("Bot manually terminated by operator.")
