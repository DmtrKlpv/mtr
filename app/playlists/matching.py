"""Сопоставление записей плейлиста с библиотекой, когда теги разъехались.

Зачем. В плейлистах исполнитель часто записан перечислением, а в библиотеке он
один, зато соавторы вынесены в название::

    плейлист:  artist="Fallaout boy, Idx, Korasakov"  title="My favorite game"
    библиотека: artist="Fallaout boy"  title="My favorite game (feat. Idx, Korasakov)"

Точное сравнение по (artist, title) такие пары не находит: исполнитель длиннее,
название с хвостом. Запись оставалась «не найдено» с пустым списком вариантов —
выбрать вручную было нечего.

Что здесь есть:

* :func:`artist_variants` — все части перечисления **плюс** исходная строка.
  Полный набор разделителей (`feat`, `ft`, `with`, `via`, `vs`, `&`, `,`, `/`,
  `x`), потому что титульный исполнитель может стоять не первым. Исходная
  строка тоже остаётся вариантом: `Simon & Garfunkel` не должно теряться.
* :func:`base_title` — название без хвоста соавторов: `(feat. …)`, `(via …)`,
  `(with …)`, `(prod. …)`, а также без ` feat. …` в конце без скобок.
* :func:`normalize_filename` — имя файла без расширения, ведущего номера трека,
  скобок и разделителей вроде `_`.
* :func:`title_keys` — ключи названия: как есть и без ведущего номера трека.
  У файлов без тегов `title` равен имени файла («13 - Numb»), и без второго
  ключа запись «Numb» из плейлиста не находилась вообще.
* :func:`_tokens` — слова названия и имени файла для нечёткого поиска: последний
  шаг, когда ни путь, ни имя файла, ни название не совпали дословно.

Главное правило: совпадения по этим правилам **приблизительные**. Поэтому
:meth:`TrackIndex.suggest` возвращает варианты с метками, а вызывающая сторона
решает, что делать: единственный вариант подставляется автоматически (иначе
плейлист на сотню «похожих» строк невозможно собрать руками), несколько —
показываются пользователю на выбор.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import PurePosixPath
from typing import Any, Iterable

# Слова, которые в скобках означают «здесь перечислены соавторы».
_COLLAB_WORDS = (
    "feat", "ft", "featuring", "with", "via", "prod", "vs", "&", "remix by",
)

# Разделители перечисления исполнителей. Порядок не важен: regex с чередованием.
_ARTIST_SPLIT = re.compile(
    r"\s*(?:"
    r"\bfeaturing\b|\bfeat\.?(?=\s)|\bft\.?(?=\s)|\bwith\b|\bvia\b|"
    r"\bvs\.?(?=\s)|\bprod\.?(?=\s)|\bx(?=\s)|\band\b|"
    r"[,;/&+×]"
    r")\s*",
    re.IGNORECASE,
)

# Хвост «… feat. X» без скобок.
_INLINE_COLLAB = re.compile(
    r"\s+(?:feat\.?|ft\.?|featuring|with|via|prod\.?)\s+.*$",
    re.IGNORECASE,
)

# Группа в скобках в конце строки: «(feat. X)», «[Official]».
_TRAILING_GROUP = re.compile(r"\s*[\(\[\{]([^\)\]\}]*)[\)\]\}]\s*$")

# Ведущий номер трека в имени файла: «01 - », «01. », «1_».
_LEADING_TRACK_NO = re.compile(r"^\s*\d{1,3}\s*[-–—.)\]]?\s+")

_PUNCT = re.compile(r"[.,;:!?'\"«»“”()\[\]{}]+")
_SPACES = re.compile(r"\s+")
_FIELD_SEP = re.compile(r"\s+[-\u2013\u2014]\s+|\s*[|/]\s*")


def _clean(text: str) -> str:
    """Нижний регистр, без пунктуации, одиночные пробелы."""
    lowered = text.replace("ё", "е").lower()
    lowered = _PUNCT.sub(" ", lowered)
    lowered = lowered.replace("_", " ")
    return _SPACES.sub(" ", lowered).strip()


def _strip_trailing_groups(text: str, *, only_collab: bool) -> tuple[str, list[str]]:
    """Срезает группы в скобках в конце строки.

    Возвращает (остаток, содержимое срезанных групп). При ``only_collab``
    срезаются только группы с соавторами: `(Official Video)` в названии трека
    может быть частью названия, а вот `(feat. X)` — точно хвост.
    """
    removed: list[str] = []
    current = text.strip()
    while True:
        match = _TRAILING_GROUP.search(current)
        if match is None:
            break
        inner = match.group(1)
        if only_collab and not _looks_like_collab(inner):
            break
        removed.append(inner)
        current = current[: match.start()].rstrip()
    return current, removed


def _looks_like_collab(inner: str) -> bool:
    lowered = inner.lower()
    if any(word in lowered for word in _COLLAB_WORDS):
        return True
    # «(Idx, Korasakov)» — перечисление без ключевого слова.
    return "," in inner


def artist_variants(value: str | None) -> list[str]:
    """Все варианты имени исполнителя из строки плейлиста.

    ``"Fallaout boy, Idx, Korasakov"`` → ``["fallaout boy", "idx", "korasakov"]``.
    Исходная строка попадает в результат последней, чтобы точное имя вроде
    ``Simon & Garfunkel`` тоже было вариантом.
    """
    if not value or not value.strip():
        return []
    text, removed = _strip_trailing_groups(value.strip(), only_collab=False)
    pieces: list[str] = [text, *removed]
    out: list[str] = []
    for piece in pieces:
        for part in _ARTIST_SPLIT.split(piece):
            cleaned = _clean(part)
            if cleaned and cleaned not in out:
                out.append(cleaned)
    whole = _clean(text)
    if whole and whole not in out:
        out.append(whole)
    return out


def base_title(value: str | None) -> str:
    """Название без хвоста соавторов — ключ для сравнения.

    ``"My favorite game (feat. Idx, Korasakov)"`` → ``"my favorite game"``.
    ``"Song (Official Video)"`` не трогаем: это часть названия, а не соавторы.
    """
    if not value or not value.strip():
        return ""
    text, _ = _strip_trailing_groups(value.strip(), only_collab=True)
    text = _INLINE_COLLAB.sub("", text)
    return _clean(text)


def normalize_filename(name: str) -> list[str]:
    """Варианты нормализованного имени файла для сравнения.

    ``"02 - Fallaout boy - My favorite game.mp3"`` →
    ``["fallaout boy my favorite game", "my favorite game", "fallaout boy"]``.

    Расширение, ведущий номер трека, скобки и подчёркивания отбрасываются.
    Вариант «только название» нужен, когда в плейлисте файл назван без
    исполнителя, а в библиотеке — с ним (и наоборот).
    """
    if not name:
        return []
    stem = PurePosixPath(name.replace("\\", "/")).name
    stem = re.sub(r"\.[A-Za-z0-9]{1,5}$", "", stem)
    stem = stem.replace("_", " ")
    stem = _LEADING_TRACK_NO.sub("", stem)
    # Хвост соавторов в имени файла тоже срезаем: «Song (feat. X).mp3».
    stem, _ = _strip_trailing_groups(stem, only_collab=True)
    stem = _INLINE_COLLAB.sub("", stem)
    # Дефисы в «полном» варианте — разделители полей, а не часть слова.
    full = _clean(re.sub(r"[-–—]+", " ", stem))
    if not full:
        return []
    out = [full]

    # «Артист - Название»: пробуем обе половины отдельно.
    parts = [p for p in re.split(r"\s+[-–—]\s+", stem) if p.strip()]
    if len(parts) >= 2:
        title_part = _clean(parts[-1])
        artist_part = _clean(parts[0])
        for piece in (title_part, artist_part):
            if piece and piece not in out:
                out.append(piece)
    return out


def title_keys(value: str | None) -> list[str]:
    """Ключи названия для индекса: как есть и без ведущего номера трека.

    Файлы без тегов попадают в базу с ``title``, равным имени файла:
    ``"13 - Numb.flac"`` → ``title="13 - Numb"``. Запись плейлиста при этом
    называется «Numb», и без второго ключа пара не находилась ни по названию,
    ни по файлу (в плейлисте имя могло быть любым). Первый ключ — точный,
    второй — тот же трек без номера.
    """
    key = base_title(value)
    if not key:
        return []
    # _clean оставляет дефис, поэтому «13 - Numb» приходит как «13 - numb»:
    # отрезаем номер вместе с разделителем.
    bare = re.sub(r"^\d{1,3}\s*[-\u2013\u2014.)\]]?\s*", "", key).strip()
    if bare and bare != key:
        return [key, bare]
    return [key]


# Слова короче трёх букв («a», «of», «the») для нечёткого поиска бесполезны:
# они есть почти в каждом названии и дают тысячи ложных пар.
_MIN_TOKEN_LEN = 3


def _tokens(value: str | None) -> frozenset[str]:
    """Слова для нечёткого поиска: нижний регистр, без пунктуации, от 3 букв."""
    if not value:
        return frozenset()
    return frozenset(t for t in _clean(value).split() if len(t) >= _MIN_TOKEN_LEN)


# Индекс библиотеки
# Метка варианта: её видит пользователь в списке выбора.
MATCH_BY_TITLE_ARTIST = "title_artist"
MATCH_BY_TITLE_BASE = "title_base"
MATCH_BY_FILENAME = "filename_norm"
MATCH_BY_FILENAME_EXACT = "filename"
MATCH_BY_TITLE_EXACT = "title"
MATCH_BY_TOKENS = "tokens"

MATCH_LABELS = {
    MATCH_BY_TITLE_ARTIST: "по названию и первому артисту",
    MATCH_BY_TITLE_BASE: "по названию без feat",
    MATCH_BY_FILENAME: "по имени файла",
    MATCH_BY_FILENAME_EXACT: "по имени файла (точно)",
    MATCH_BY_TITLE_EXACT: "по названию (точно)",
    MATCH_BY_TOKENS: "по словам названия",
}


@dataclass(slots=True)
class TrackIndex:
    """Индекс живых треков для приблизительного поиска.

    Строится один раз на импорт или ресинк: сравнение идёт в памяти, а не
    N запросами к SQLite. На библиотеке 38 000 треков это ~10 МБ и один
    проход по таблице.
    """

    by_title: dict[str, list[dict[str, Any]]] = field(default_factory=dict)
    by_filename: dict[str, list[dict[str, Any]]] = field(default_factory=dict)
    by_token: dict[str, list[dict[str, Any]]] = field(default_factory=dict)
    size: int = 0

    @classmethod
    def build(cls, rows: Iterable[dict[str, Any]]) -> "TrackIndex":
        index = cls()
        for row in rows:
            if row_dict := dict(row):
                if row_dict.get("missing"):
                    continue
                index._add(row_dict)
        return index

    def _add(self, row: dict[str, Any]) -> None:
        self.size += 1
        keys = title_keys(row.get("title"))
        variants = normalize_filename(str(row.get("filename") or row.get("path") or ""))
        for key in keys:
            self.by_title.setdefault(key, []).append(row)
        for variant in variants:
            self.by_filename.setdefault(variant, []).append(row)
        # Один и тот же трек по разным токенам попадает в разные списки — это нормально:
        # suggest() считает попадания по id и отбрасывает дубликаты.
        for token in _tokens(" ".join(keys + variants)):
            self.by_token.setdefault(token, []).append(row)

    def _token_hits(
        self, query: frozenset[str], skip: set[int], artist_tokens: frozenset[str]
    ) -> list[tuple[int, dict[str, Any], int]]:
        """Треки, в названии или имени файла которых есть слова запроса.

        Одно-два слова требуем целиком, длинные названия — на 70%: опечатка в
        одном слове не должна превращать запись в «не найдено». Совпадение по
        исполнителю поднимает вариант выше прочих с тем же набором слов.
        """
        if not query:
            return []
        need = len(query) if len(query) <= 2 else -(-len(query) * 7 // 10)
        hits: dict[int, int] = {}
        rows: dict[int, dict[str, Any]] = {}
        for token in query:
            for row in self.by_token.get(token, ()):
                track_id = int(row.get("id") or 0)
                if not track_id or track_id in skip:
                    continue
                rows[track_id] = row
                hits[track_id] = hits.get(track_id, 0) + 1
        found: list[tuple[int, dict[str, Any], int]] = []
        for track_id, count in hits.items():
            if count < need:
                continue
            row = rows[track_id]
            score = count * 2
            if artist_tokens & _tokens(str(row.get("artist") or "")):
                score += 3
            found.append((track_id, row, score))
        found.sort(key=lambda item: (-item[2], str(item[1].get("path") or "")))
        return found

    def suggest(
        self,
        *,
        title: str | None,
        artist: str | None,
        filename: str | None = None,
        limit: int = 5,
        exclude: set[int] | None = None,
    ) -> list[tuple[dict[str, Any], str]]:
        """Варианты трека для записи плейлиста, в порядке убывания точности.

        Возвращает пары (трек, метка совпадения). Пустой список — вариантов нет.
        Сама ничего не выбирает: решение за вызывающей стороной, но если вариант
        ровно один, подставлять его можно — других кандидатов нет.
        """
        if limit <= 0:
            return []
        skip = exclude or set()
        seen: dict[int, tuple[dict[str, Any], str]] = {}

        wanted_title = base_title(title)
        artists = artist_variants(artist)

        def add(row: dict[str, Any], label: str) -> None:
            track_id = int(row.get("id") or 0)
            if not track_id or track_id in skip or track_id in seen:
                return
            seen[track_id] = (row, label)

        # 1. Базовое название и исполнитель из перечисления.
        if wanted_title and artists:
            for row in self.by_title.get(wanted_title, ()):
                row_artist = _clean(str(row.get("artist") or ""))
                if row_artist and row_artist in artists:
                    add(row, MATCH_BY_TITLE_ARTIST)

        # 2. Базовое название, исполнитель любой: пусть пользователь посмотрит.
        if wanted_title:
            for row in self.by_title.get(wanted_title, ()):
                add(row, MATCH_BY_TITLE_BASE)

        # 2b. «Исполнитель - Название» прямо в названии записи.
        #     В m3u название часто пишут вместе с исполнителем («Linkin Park - Numb»), а в базе файл
        #     без тегов лежит как «13 - Numb» (ключи «13 - numb» и «numb»). Целиком такое название
        #     в индексе не встречается, поэтому пробуем ещё и половины после разделителя.
        if wanted_title and _FIELD_SEP.search(wanted_title):
            for piece in _FIELD_SEP.split(wanted_title):
                piece = piece.strip()
                if not piece or piece == wanted_title:
                    continue
                for key in title_keys(piece):
                    for row in self.by_title.get(key, ()):
                        add(row, MATCH_BY_TITLE_BASE)

        # 3. Нормализованное имя файла из пути плейлиста.
        if filename:
            for variant in normalize_filename(filename):
                for row in self.by_filename.get(variant, ()):
                    add(row, MATCH_BY_FILENAME)

        # 4. Слова названия и имени файла — когда дословно не совпало ничего.
        #    Сюда попадает, например, «Linkin Park - Numb» при файле «13 - Numb.flac»
        #    без тегов: слово «numb» есть и там, и там.
        token_score: dict[int, int] = {}
        wanted_tokens = _tokens(wanted_title)
        artist_tokens: frozenset[str] = frozenset()
        for variant in artists:
            artist_tokens |= _tokens(variant)

        query_sets: list[frozenset[str]] = []
        if wanted_tokens:
            query_sets.append(wanted_tokens)
            # Название записано вместе с исполнителем («Linkin Park Numb»), а
            # исполнитель в поле artist: сравниваем ещё и остаток без его слов.
            rest = wanted_tokens - artist_tokens
            if rest and rest != wanted_tokens:
                query_sets.append(rest)
        if filename:
            for variant in normalize_filename(filename):
                toks = _tokens(variant)
                if toks and toks not in query_sets:
                    query_sets.append(toks)

        for query in query_sets:
            statement = self._token_hits(query, skip | set(seen), artist_tokens)
            if not statement:
                continue
            for track_id, row, score in statement:
                add(row, MATCH_BY_TOKENS)
                if track_id in seen:
                    token_score[track_id] = score
            break

        rank = {
            MATCH_BY_TITLE_ARTIST: 0,
            MATCH_BY_TITLE_BASE: 1,
            MATCH_BY_FILENAME: 2,
            MATCH_BY_TOKENS: 3,
        }
        ordered = sorted(
            seen.values(),
            key=lambda pair: (
                rank.get(pair[1], 9),
                -token_score.get(int(pair[0].get("id") or 0), 0),
                str(pair[0].get("path") or ""),
            ),
        )
        return ordered[:limit]
