-- 05-advanced-features.sql: Розширені можливості (Рівень 2)

-- ============================================================
-- Крок 1. Додавання нових таблиць (reservations, audit_log)
-- ============================================================

CREATE TABLE reservations (
    reservation_id SERIAL PRIMARY KEY,
    book_id INTEGER NOT NULL,
    reader_id INTEGER NOT NULL,
    reservation_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    expiration_date TIMESTAMP NOT NULL,
    status VARCHAR(20) DEFAULT 'Active' CHECK (status IN ('Active', 'Fulfilled', 'Cancelled', 'Expired')),
    FOREIGN KEY (book_id) REFERENCES books(book_id) ON DELETE CASCADE,
    FOREIGN KEY (reader_id) REFERENCES readers(reader_id) ON DELETE CASCADE
);

CREATE TABLE audit_log (
    log_id SERIAL PRIMARY KEY,
    table_name VARCHAR(50) NOT NULL,
    operation VARCHAR(10) NOT NULL,
    record_id INTEGER NOT NULL,
    old_data JSONB,
    new_data JSONB,
    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    changed_by VARCHAR(100) DEFAULT CURRENT_USER
);

-- ============================================================
-- Крок 2. Складна транзакція повернення книги та виконання бронювання
-- ============================================================

-- Підготовка тестового бронювання на книгу 1 для читача 2
INSERT INTO reservations (book_id, reader_id, expiration_date)
VALUES (1, 2, CURRENT_TIMESTAMP + INTERVAL '3 days')
RETURNING reservation_id, book_id, reader_id, status;

BEGIN;

-- 1. Оновлюємо запис про видачу (повернення книги)
UPDATE lendings
SET return_date = CURRENT_DATE
WHERE lending_id = 1 AND return_date IS NULL
RETURNING lending_id, book_id, reader_id, return_date;

-- 2. Збільшуємо кількість доступних примірників
UPDATE books
SET available_copies = available_copies + 1
WHERE book_id = (SELECT book_id FROM lendings WHERE lending_id = 1)
RETURNING book_id, title, available_copies;

-- 3. Перевіряємо активні бронювання на цю книгу
SELECT reservation_id, reader_id, reservation_date
FROM reservations
WHERE book_id = (SELECT book_id FROM lendings WHERE lending_id = 1)
  AND status = 'Active'
ORDER BY reservation_date
LIMIT 1;

-- 4. Змінюємо статус найстарішого активного бронювання на 'Fulfilled'
UPDATE reservations
SET status = 'Fulfilled'
WHERE reservation_id = (
    SELECT reservation_id
    FROM reservations
    WHERE book_id = (SELECT book_id FROM lendings WHERE lending_id = 1)
      AND status = 'Active'
    ORDER BY reservation_date
    LIMIT 1
)
RETURNING reservation_id, status;

COMMIT;

-- Перевірка результату складної транзакції
SELECT
    l.lending_id,
    b.title,
    r1.first_name || ' ' || r1.last_name AS borrower,
    l.return_date,
    r2.first_name || ' ' || r2.last_name AS next_reader,
    res.status AS reservation_status
FROM lendings l
JOIN books b ON l.book_id = b.book_id
JOIN readers r1 ON l.reader_id = r1.reader_id
LEFT JOIN reservations res ON b.book_id = res.book_id AND res.reservation_id = currval('reservations_reservation_id_seq')
LEFT JOIN readers r2 ON res.reader_id = r2.reader_id
WHERE l.lending_id = 1;

-- ============================================================
-- Крок 3. Точки збереження SAVEPOINT
-- ============================================================

BEGIN;

INSERT INTO authors (first_name, last_name, birth_year, country)
VALUES ('Ольга', 'Кобилянська', 1863, 'Україна')
RETURNING author_id;

SAVEPOINT after_author;

INSERT INTO books (isbn, title, author_id, publication_year, genre, total_copies, available_copies)
VALUES ('978-966-03-4566-7', 'Земля', currval('authors_author_id_seq'), 1902, 'Роман', 3, 3)
RETURNING book_id, title;

SAVEPOINT after_first_book;

-- Спроба додати дублікат ISBN викличе помилку unique constraint
INSERT INTO books (isbn, title, author_id, publication_year, genre)
VALUES ('978-966-03-4566-7', 'Інша книга', currval('authors_author_id_seq'), 1905, 'Роман');

-- Частковий відкат до точки після першої книги
ROLLBACK TO SAVEPOINT after_first_book;

-- Додаємо другу книгу з унікальним ISBN
INSERT INTO books (isbn, title, author_id, publication_year, genre, total_copies, available_copies)
VALUES ('978-966-03-4567-4', 'Царівна', currval('authors_author_id_seq'), 1896, 'Повість', 2, 2)
RETURNING book_id, title;

COMMIT;

-- Перевірка результату SAVEPOINT
SELECT a.author_id, a.first_name, a.last_name, b.book_id, b.title, b.isbn
FROM authors a
JOIN books b ON a.author_id = b.author_id
WHERE a.last_name = 'Кобилянська'
ORDER BY b.book_id;

-- ============================================================
-- Крок 4. Каскадні операції (ON DELETE CASCADE)
-- ============================================================

BEGIN;

INSERT INTO authors (first_name, last_name, birth_year, country)
VALUES ('Тестовий', 'Автор', 1900, 'Україна')
RETURNING author_id;

INSERT INTO books (isbn, title, author_id, publication_year, genre, total_copies, available_copies)
VALUES ('978-966-00-0000-0', 'Тестова книга', currval('authors_author_id_seq'), 2000, 'Тест', 1, 0)
RETURNING book_id;

INSERT INTO reservations (book_id, reader_id, expiration_date)
VALUES (currval('books_book_id_seq'), 1, CURRENT_TIMESTAMP + INTERVAL '7 days')
RETURNING reservation_id;

COMMIT;

-- Перевірка зв'язків перед видаленням
SELECT b.book_id, b.title, b.isbn, r.reservation_id, r.status
FROM books b
LEFT JOIN reservations r ON b.book_id = r.book_id
WHERE b.isbn = '978-966-00-0000-0';

-- Видалення книги (бронювання видалиться каскадно)
DELETE FROM books
WHERE isbn = '978-966-00-0000-0'
RETURNING book_id, title;

-- Перевірка, що бронювання видалилося
SELECT COUNT(*) AS orphan_reservations
FROM reservations
WHERE book_id NOT IN (SELECT book_id FROM books);

-- Тепер автора можна видалити, оскільки у нього немає книг
DELETE FROM authors
WHERE first_name = 'Тестовий' AND last_name = 'Автор'
RETURNING author_id, first_name, last_name;

-- ============================================================
-- Крок 5. Тригери для автоматичного аудиту змін
-- ============================================================

CREATE OR REPLACE FUNCTION log_books_changes()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO audit_log (table_name, operation, record_id, new_data)
        VALUES ('books', 'INSERT', NEW.book_id, row_to_json(NEW)::jsonb);
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO audit_log (table_name, operation, record_id, old_data, new_data)
        VALUES ('books', 'UPDATE', NEW.book_id, row_to_json(OLD)::jsonb, row_to_json(NEW)::jsonb);
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO audit_log (table_name, operation, record_id, old_data)
        VALUES ('books', 'DELETE', OLD.book_id, row_to_json(OLD)::jsonb);
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER books_audit_trigger
AFTER INSERT OR UPDATE OR DELETE ON books
FOR EACH ROW
EXECUTE FUNCTION log_books_changes();

-- Тестування тригера (INSERT, UPDATE, DELETE)
INSERT INTO books (isbn, title, author_id, publication_year, genre, total_copies, available_copies)
VALUES ('978-966-03-9999-9', 'Нова книга', 2, 2024, 'Сучасна', 5, 5);

UPDATE books
SET available_copies = available_copies - 1
WHERE isbn = '978-966-03-9999-9';

DELETE FROM books WHERE isbn = '978-966-03-9999-9';

-- Перегляд логу змін
SELECT
    log_id,
    operation,
    record_id,
    COALESCE(new_data->>'title', old_data->>'title') AS title,
    old_data->>'available_copies' AS old_copies,
    new_data->>'available_copies' AS new_copies,
    to_char(changed_at, 'YYYY-MM-DD HH24:MI:SS') AS changed_time,
    changed_by
FROM audit_log
WHERE table_name = 'books'
ORDER BY log_id DESC
LIMIT 10;

-- ============================================================
-- Крок 6. Блокування записів (FOR UPDATE) при паралельному доступі
-- ============================================================
-- Для демонстрації виконайте ці два блоки одночасно у двох окремих вкладках Query Tool або сесіях psql:
--
-- Сесія 1:
-- BEGIN;
-- SELECT book_id, title, available_copies FROM books WHERE book_id = 1 FOR UPDATE;
-- SELECT pg_sleep(5);
-- UPDATE books SET available_copies = available_copies - 1 WHERE book_id = 1 RETURNING book_id, available_copies;
-- COMMIT;
--
-- Сесія 2 (запустити через 1 сек після Сесії 1):
-- BEGIN;
-- SELECT book_id, title, available_copies FROM books WHERE book_id = 1 FOR UPDATE;
-- UPDATE books SET available_copies = available_copies - 1 WHERE book_id = 1 RETURNING book_id, available_copies;
-- COMMIT;
