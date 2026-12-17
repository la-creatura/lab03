-- 03-basic-operations.sql: Безпечні операції модифікації (Рівень 1, Кроки 3 та 6)

-- ============================================================
-- Крок 3. Безпечне оновлення записів з обов'язковим WHERE
-- ============================================================

-- Перевірка перед оновленням
SELECT book_id, title, total_copies, available_copies
FROM books
WHERE book_id = 1;

-- Оновлення кількості доступних примірників
UPDATE books
SET available_copies = available_copies - 1
WHERE book_id = 1 AND available_copies > 0
RETURNING book_id, title, total_copies, available_copies;

-- Перевірка кількості записів для жанру 'Поезія' перед оновленням
SELECT COUNT(*) AS poetry_count FROM books WHERE genre = 'Поезія';

-- Безпечне оновлення тільки для поезії
UPDATE books
SET total_copies = total_copies + 2
WHERE genre = 'Поезія'
RETURNING book_id, title, total_copies, available_copies;

-- ============================================================
-- Крок 6. Безпечне видалення з перевіркою зовнішніх ключів
-- ============================================================

-- Перевірка неактивних читачів без активних видач
SELECT r.reader_id, r.first_name, r.last_name, r.status,
       COUNT(l.lending_id) AS active_lendings
FROM readers r
LEFT JOIN lendings l ON r.reader_id = l.reader_id AND l.return_date IS NULL
GROUP BY r.reader_id, r.first_name, r.last_name, r.status
HAVING COUNT(l.lending_id) = 0 AND r.status = 'Inactive';

-- Створення тестового неактивного читача для демонстрації видалення
INSERT INTO readers (first_name, last_name, email, library_card_number, status)
VALUES ('Тестовий', 'Читач', 'test@example.com', 'LIB-TEST-001', 'Inactive')
RETURNING reader_id, first_name, last_name, status;

-- Безпечне видалення неактивних читачів без боргів
DELETE FROM readers
WHERE status = 'Inactive'
  AND reader_id NOT IN (
      SELECT DISTINCT reader_id
      FROM lendings
      WHERE return_date IS NULL
  )
RETURNING reader_id, first_name, last_name;

-- Перевірка, що тестовий запис видалено
SELECT COUNT(*) AS remaining_test_readers
FROM readers
WHERE library_card_number = 'LIB-TEST-001';
