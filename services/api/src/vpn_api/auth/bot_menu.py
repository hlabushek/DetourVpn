"""Static bot menu (welcome page and sections). Mirrors apps/telegram-bot/tgcloud/lib/menu.js."""

from typing import Any

PAGES = frozenset({"home", "cabinet", "android", "connect", "help", "privacy"})

WELCOME_TEXT = (
    "DetourVpn\nВаш маршрут под контролем.\n\n"
    "Приложение Android управляет подключением. "
    "В кабинете — трафик, история и доступные бонусы.\n\n"
    "Сервис в закрытой бете: возможны сбои. Выберите нужный раздел."
)


LOGIN_PROMPT = (
    "Продолжите вход в Mini App. Код придёт в личный чат с ботом; "
    "введите его только в Android-приложении. Не пересылайте код."
)


def _cb(text: str, data: str) -> dict[str, Any]:
    return {"text": text, "callback_data": data}


def login_markup(mini_app_url: str, attempt: str) -> dict[str, Any]:
    """Buttons under a login code: continue in the Mini App (if configured) and back to menu."""
    rows: list[list[dict[str, Any]]] = []
    if mini_app_url:
        login_url = f"{mini_app_url}#login_attempt={attempt}"
        rows.append([{"text": "Продолжить вход", "web_app": {"url": login_url}}])
    rows.append([_cb("‹ Главное меню", "home")])
    return {"inline_keyboard": rows}


def menu_view(
    page: str, mini_app_url: str, android_url: str, support_url: str
) -> tuple[str, dict[str, Any]]:
    """Return (text, reply_markup) for a page. Empty URLs omit their buttons."""
    if page not in PAGES:
        page = "home"
    rows: list[list[dict[str, Any]]] = []
    if page == "home":
        text = WELCOME_TEXT
        rows.append(
            [{"text": "◈ Открыть кабинет", "web_app": {"url": mini_app_url}}]
            if mini_app_url
            else [_cb("◈ Кабинет", "cabinet")]
        )
        rows.append([_cb("↓ Android", "android"), _cb("Как подключиться", "connect")])
        rows.append([_cb("Помощь", "help"), _cb("Данные и приватность", "privacy")])
        if support_url:
            rows.append([{"text": "Написать в поддержку", "url": support_url}])
        return text, {"inline_keyboard": rows}
    if page == "cabinet":
        if mini_app_url:
            text = (
                "Ваш кабинет\n\nБаланс, история трафика, доступные бонусы и приглашения — "
                "в Mini App. VPN подключается в Android-приложении."
            )
            rows.append([{"text": "Открыть кабинет", "web_app": {"url": mini_app_url}}])
        else:
            text = (
                "Ваш кабинет\n\nMini App уже разработан, но публичный адрес пока не настроен. "
                "Кнопка открытия появится здесь после настройки."
            )
    elif page == "android":
        if android_url:
            text = (
                "DetourVpn для Android\n\nОткройте страницу загрузки и следуйте инструкции "
                "установки. Сейчас это тестовая версия: подключение до 60 секунд с резервом "
                "1 048 576 байт."
            )
            rows.append([{"text": "Открыть загрузку Android", "url": android_url}])
        else:
            text = (
                "DetourVpn для Android\n\nПриложение находится на этапе тестирования. "
                "Публичная ссылка на скачивание пока не опубликована.\n\nТекущие ограничения: "
                "подключение до 60 секунд с резервом 1 048 576 байт."
            )
        rows.append([_cb("Как подключиться", "connect")])
    elif page == "connect":
        if mini_app_url:
            text = (
                "Как подключиться\n\n1. Откройте DetourVpn на Android и начните вход.\n"
                "2. Перейдите в бота по выданной ссылке и нажмите Start.\n"
                "3. Нажмите «Продолжить вход», проверьте личный чат с ботом и введите код в "
                "исходное Android-приложение.\n4. Выберите сервер, нажмите «Подключить» и "
                "подтвердите системное разрешение Android.\n\nКод выдаётся только для "
                "короткой попытки входа и не вводится в этом боте или Mini App."
            )
        else:
            text = (
                "Как подключиться\n\n1. Откройте DetourVpn на Android и начните вход.\n"
                "2. Перейдите в бота по выданной ссылке и нажмите Start.\n\nВход пока не "
                "включён: для закрытой beta-среды не настроен HTTPS адрес Mini App. Код не "
                "выпускается. Не используйте временный staging для личного трафика."
            )
        rows.append([_cb("Приложение Android", "android")])
    elif page == "help":
        text = (
            "Помощь\n\nНет подключения? Проверьте интернет и выберите другой сервер в "
            "приложении. Соединение оборвалось? Нажмите «Подключить» ещё раз и разрешите "
            "приложению работать в фоне без ограничений батареи (Настройки → «Работа в "
            "фоне»). В кабинете написано «Доступ пока не открыт»? Нажмите «Скопировать ID» и "
            "отправьте число в поддержку.\n\nНе присылайте код входа, токены, ключи, "
            "конфигурацию VPN или историю посещённых сайтов. Для обращения достаточно версии "
            "приложения (Настройки), что вы нажимали и текста ошибки."
        )
        if support_url:
            rows.append([{"text": "Связаться с поддержкой", "url": support_url}])
        else:
            text += (
                "\n\nКанал поддержки пока не опубликован. Сообщения в этом боте не создают "
                "обращение оператору."
            )
    else:  # privacy
        text = (
            "Данные и приватность\n\nЭтот serverless-бот обрабатывает личные сообщения и "
            "нажатия кнопок. Код меню не сохраняет их текст, файлы, код входа или историю "
            "сайтов.\n\nДля защиты от повторов и частых запросов хранятся ID обновления до "
            "24 часов и счётчик с Telegram ID до 2 минут. Истёкшие записи удаляются при "
            "следующем допустимом обращении. История самого чата остаётся в Telegram по его "
            "правилам.\n\nЭто описание текущего тестового бота, а не политика готового "
            "коммерческого сервиса."
        )
    rows.append([_cb("‹ Главное меню", "home")])
    return text, {"inline_keyboard": rows}
