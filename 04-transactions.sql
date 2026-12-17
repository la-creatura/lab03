-- 04-transactions.sql: Робота з транзакціями та ROLLBACK (Рівень 1, Кроки 4 та 5)

-- ============================================================
-- Крок 4. Транзакція видачі книги (BEGIN ... COMMIT)
-- ============================================================

BEGIN;

-- Додаємо запис про видачу
INSERT INTO lendings (book_id, reader_id, due_date)
VALUES (1, 1, CURRENT_DATE + INTERVAL '14 days')
RETURNING lending_id, book_id, reader_id, lending_date, due_date;

-- Зменшуємо кількість доступних примірників
UPDATE books
SET available_copies = available_copies - 1
WHERE book_id = 1 AND available_copies > 0
RETURNING book_id, title, available_copies;

-- Перевірка коректності операцій перед фіксацією
SELECT l.lending_id, b.title, r.first_name, r.last_name, l.due_date
FROM lendings l
JOIN books b ON l.book_id = b.book_id
JOIN readers r ON l.reader_id = r.reader_id
WHERE l.lending_id = currval('lendings_lending_id_seq');

COMMIT;

-- ============================================================
-- Крок 5. Демонстрація ROLLBACK при порушенні обмежень
-- ============================================================
-- Примітка: у pgAdmin / psql виконайте блок нижче. Команда DELETE викличе
-- помилку FOREIGN KEY (ON DELETE RESTRICT), після чого ROLLBACK поверне стан БД.

BEGIN;

-- Перевірка наявності книг автора
SELECT book_id, title FROM books WHERE author_id = 1;

-- Спроба видалення автора, у якого є книги (викличе помилку)
DELETE FROM authors WHERE author_id = 1;

ROLLBACK;

-- Перевірка, що дані автора не змінилися
SELECT author_id, first_name, last_name, birth_year, country
FROM authors
WHERE author_id = 1;
