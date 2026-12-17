-- 06-creative-extensions.sql: Творче розширення (Рівень 3, Кроки 1-6)

-- ============================================================
-- Крок 1. Система версіонування записів (books_versions)
-- ============================================================

CREATE TABLE books_versions (
    version_id SERIAL PRIMARY KEY,
    book_id INTEGER NOT NULL,
    version_number INTEGER NOT NULL,
    data JSONB NOT NULL,
    valid_from TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    valid_to TIMESTAMP,
    created_by VARCHAR(100) DEFAULT CURRENT_USER,
    UNIQUE(book_id, version_number)
);

CREATE OR REPLACE FUNCTION create_book_version()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_version_number INTEGER;
    v_now TIMESTAMP := clock_timestamp();
BEGIN
    UPDATE books_versions
    SET valid_to = v_now
    WHERE book_id = NEW.book_id AND valid_to IS NULL;

    SELECT COALESCE(MAX(version_number), 0) + 1
    INTO v_version_number
    FROM books_versions
    WHERE book_id = NEW.book_id;

    INSERT INTO books_versions (book_id, version_number, data, valid_from)
    VALUES (NEW.book_id, v_version_number, row_to_json(NEW)::jsonb, v_now);

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER book_versioning_trigger
AFTER INSERT OR UPDATE ON books
FOR EACH ROW
EXECUTE FUNCTION create_book_version();

CREATE OR REPLACE FUNCTION get_book_version(p_book_id INTEGER, p_date TIMESTAMP)
RETURNS JSONB AS $$
BEGIN
    RETURN (
        SELECT data
        FROM books_versions
        WHERE book_id = p_book_id
          AND valid_from <= p_date
          AND (valid_to IS NULL OR valid_to > p_date)
        ORDER BY version_number DESC
        LIMIT 1
    );
END;
$$ LANGUAGE plpgsql;

-- Тестування версіонування (невеликі паузи гарантують різні мітки часу valid_from)
INSERT INTO books (isbn, title, author_id, publication_year, genre, total_copies, available_copies)
VALUES ('978-966-03-7777-7', 'Версійована книга', 3, 2020, 'Тест', 10, 10);

SELECT pg_sleep(0.1);
UPDATE books SET available_copies = 8 WHERE isbn = '978-966-03-7777-7';

SELECT pg_sleep(0.1);
UPDATE books SET available_copies = 5, genre = 'Оновлений жанр' WHERE isbn = '978-966-03-7777-7';

-- Перегляд усіх версій
SELECT
    version_id,
    book_id,
    version_number,
    data->>'title' AS title,
    data->>'available_copies' AS copies,
    data->>'genre' AS genre,
    to_char(valid_from, 'YYYY-MM-DD HH24:MI:SS.MS') AS valid_from,
    to_char(valid_to, 'YYYY-MM-DD HH24:MI:SS.MS') AS valid_to
FROM books_versions
WHERE book_id = (SELECT book_id FROM books WHERE isbn = '978-966-03-7777-7')
ORDER BY version_number;

-- Перевірка отримання версії #2 за її міткою часу valid_from
SELECT get_book_version(
    (SELECT book_id FROM books WHERE isbn = '978-966-03-7777-7'),
    (SELECT valid_from FROM books_versions
     WHERE book_id = (SELECT book_id FROM books WHERE isbn = '978-966-03-7777-7')
       AND version_number = 2)
) AS version_2_snapshot;

-- ============================================================
-- Крок 2. Відкладені операції (scheduled_operations)
-- ============================================================

CREATE TABLE scheduled_operations (
    operation_id SERIAL PRIMARY KEY,
    operation_type VARCHAR(50) NOT NULL,
    target_table VARCHAR(50) NOT NULL,
    operation_data JSONB NOT NULL,
    scheduled_for TIMESTAMP NOT NULL,
    status VARCHAR(20) DEFAULT 'Pending' CHECK (status IN ('Pending', 'Executed', 'Failed', 'Cancelled')),
    executed_at TIMESTAMP,
    error_message TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE OR REPLACE FUNCTION execute_scheduled_operations()
RETURNS INTEGER AS $$
DECLARE
    v_operation RECORD;
    v_count INTEGER := 0;
BEGIN
    FOR v_operation IN
        SELECT * FROM scheduled_operations
        WHERE status = 'Pending' AND scheduled_for <= clock_timestamp()
        ORDER BY scheduled_for, operation_id
    LOOP
        BEGIN
            CASE v_operation.operation_type
                WHEN 'UPDATE_BOOK_STATUS' THEN
                    UPDATE books
                    SET available_copies = (v_operation.operation_data->>'available_copies')::INTEGER
                    WHERE book_id = (v_operation.operation_data->>'book_id')::INTEGER;

                WHEN 'EXPIRE_RESERVATION' THEN
                    UPDATE reservations
                    SET status = 'Expired'
                    WHERE reservation_id = (v_operation.operation_data->>'reservation_id')::INTEGER;

                WHEN 'BLOCK_READER' THEN
                    UPDATE readers
                    SET status = 'Blocked'
                    WHERE reader_id = (v_operation.operation_data->>'reader_id')::INTEGER;

                ELSE
                    RAISE EXCEPTION 'Unknown operation_type: %', v_operation.operation_type;
            END CASE;

            UPDATE scheduled_operations
            SET status = 'Executed', executed_at = clock_timestamp()
            WHERE operation_id = v_operation.operation_id;

            v_count := v_count + 1;
        EXCEPTION WHEN OTHERS THEN
            UPDATE scheduled_operations
            SET status = 'Failed',
                executed_at = clock_timestamp(),
                error_message = SQLERRM
            WHERE operation_id = v_operation.operation_id;
        END;
    END LOOP;

    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

-- Тестування відкладеної операції
INSERT INTO reservations (book_id, reader_id, expiration_date, status)
VALUES (2, 3, CURRENT_TIMESTAMP + INTERVAL '1 minute', 'Active')
RETURNING reservation_id;

INSERT INTO scheduled_operations (operation_type, target_table, operation_data, scheduled_for)
VALUES (
    'EXPIRE_RESERVATION',
    'reservations',
    jsonb_build_object('reservation_id', currval('reservations_reservation_id_seq')),
    clock_timestamp() + INTERVAL '1 second'
)
RETURNING operation_id, operation_type, status, scheduled_for;

SELECT pg_sleep(1.2);
SELECT execute_scheduled_operations() AS executed_operations_count;

SELECT operation_id, operation_type, status, executed_at, error_message
FROM scheduled_operations
ORDER BY operation_id;

SELECT reservation_id, status
FROM reservations
WHERE reservation_id = currval('reservations_reservation_id_seq');

-- Планування майбутньої операції блокування читача
INSERT INTO scheduled_operations (operation_type, target_table, operation_data, scheduled_for)
VALUES (
    'BLOCK_READER',
    'readers',
    jsonb_build_object('reader_id', 4),
    CURRENT_TIMESTAMP + INTERVAL '5 minutes'
)
RETURNING operation_id, operation_type, status, scheduled_for;

-- ============================================================
-- Крок 3. Складна бізнес-логіка (extend_lending)
-- ============================================================

CREATE OR REPLACE FUNCTION extend_lending(
    p_lending_id INTEGER,
    p_days INTEGER DEFAULT 7
)
RETURNS TABLE (
    success BOOLEAN,
    message TEXT,
    new_due_date DATE
) AS $$
DECLARE
    v_reader_status VARCHAR(20);
    v_overdue_count INTEGER;
    v_current_due_date DATE;
    v_reader_id INTEGER;
BEGIN
    SELECT r.status, l.due_date, l.reader_id
    INTO v_reader_status, v_current_due_date, v_reader_id
    FROM lendings l
    JOIN readers r ON l.reader_id = r.reader_id
    WHERE l.lending_id = p_lending_id AND l.return_date IS NULL;

    IF NOT FOUND THEN
        RETURN QUERY SELECT FALSE, 'Видача не знайдена або книга вже повернена'::TEXT, NULL::DATE;
        RETURN;
    END IF;

    IF v_reader_status = 'Blocked' THEN
        RETURN QUERY SELECT FALSE, 'Читач заблокований'::TEXT, NULL::DATE;
        RETURN;
    END IF;

    SELECT COUNT(*)
    INTO v_overdue_count
    FROM lendings
    WHERE reader_id = v_reader_id
      AND return_date IS NULL
      AND due_date < CURRENT_DATE;

    IF v_overdue_count > 0 THEN
        RETURN QUERY SELECT FALSE, 'У читача є прострочені книги'::TEXT, NULL::DATE;
        RETURN;
    END IF;

    UPDATE lendings
    SET due_date = due_date + p_days
    WHERE lending_id = p_lending_id;

    RETURN QUERY SELECT TRUE, 'Термін продовжено'::TEXT, (v_current_due_date + p_days)::DATE;
END;
$$ LANGUAGE plpgsql;

-- Тест 1: Успішне продовження
INSERT INTO lendings (book_id, reader_id, due_date)
VALUES (2, 2, CURRENT_DATE + INTERVAL '7 days')
RETURNING lending_id, due_date;

SELECT * FROM extend_lending(currval('lendings_lending_id_seq')::INTEGER, 14);

-- Тест 2: Заблокований читач
UPDATE readers SET status = 'Blocked' WHERE reader_id = 2;
SELECT * FROM extend_lending(currval('lendings_lending_id_seq')::INTEGER, 7);

-- Тест 3: Читач має прострочені книги
UPDATE readers SET status = 'Active' WHERE reader_id = 2;
INSERT INTO lendings (book_id, reader_id, lending_date, due_date)
VALUES (3, 2, CURRENT_DATE - INTERVAL '20 days', CURRENT_DATE - INTERVAL '5 days');

-- Перевірка продовження попередньої активної видачі (lending_id = 2)
SELECT * FROM extend_lending(2, 7);

-- ============================================================
-- Крок 4. Система прав доступу (ролі та користувачі)
-- ============================================================

CREATE ROLE librarian_read;
CREATE ROLE librarian_write;
CREATE ROLE library_admin;

GRANT SELECT ON ALL TABLES IN SCHEMA public TO librarian_read;

GRANT SELECT, INSERT, UPDATE ON books, lendings, reservations TO librarian_write;
GRANT DELETE ON reservations TO librarian_write;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO librarian_write;

GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO library_admin;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO library_admin;

CREATE USER librarian1 WITH PASSWORD 'secure_password1';
CREATE USER librarian2 WITH PASSWORD 'secure_password2';
CREATE USER admin1 WITH PASSWORD 'admin_password';

GRANT librarian_read TO librarian1;
GRANT librarian_write TO librarian2;
GRANT library_admin TO admin1;

-- Перевірка прав librarian1 (тільки читання)
SET ROLE librarian1;
SELECT book_id, title, available_copies FROM books ORDER BY book_id LIMIT 3;
-- Наступний запит повинен завершитися помилкою доступу:
-- UPDATE books SET available_copies = 5 WHERE book_id = 1;
RESET ROLE;

-- Перевірка прав librarian2 (читання та запис у дозволені таблиці)
SET ROLE librarian2;
UPDATE books SET available_copies = available_copies WHERE book_id = 1 RETURNING book_id, title, available_copies;
-- Наступний запит повинен завершитися помилкою доступу:
-- DELETE FROM authors WHERE author_id = 1;
RESET ROLE;

-- ============================================================
-- Крок 5. Автоматичне відновлення (контрольні точки backup_points)
-- ============================================================

CREATE TABLE backup_points (
    backup_id SERIAL PRIMARY KEY,
    backup_name VARCHAR(100) NOT NULL,
    backup_timestamp TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    description TEXT,
    data_snapshot JSONB
);

CREATE OR REPLACE FUNCTION create_backup_point(p_name VARCHAR, p_description TEXT DEFAULT NULL)
RETURNS INTEGER AS $$
DECLARE
    v_backup_id INTEGER;
    v_snapshot JSONB;
BEGIN
    SELECT jsonb_build_object(
        'authors', COALESCE((SELECT jsonb_agg(row_to_json(a) ORDER BY a.author_id) FROM authors a), '[]'::jsonb),
        'readers', COALESCE((SELECT jsonb_agg(row_to_json(r) ORDER BY r.reader_id) FROM readers r), '[]'::jsonb),
        'books', COALESCE((SELECT jsonb_agg(row_to_json(b) ORDER BY b.book_id) FROM books b), '[]'::jsonb),
        'lendings', COALESCE((SELECT jsonb_agg(row_to_json(l) ORDER BY l.lending_id) FROM lendings l), '[]'::jsonb),
        'reservations', COALESCE((SELECT jsonb_agg(row_to_json(res) ORDER BY res.reservation_id) FROM reservations res), '[]'::jsonb)
    ) INTO v_snapshot;

    INSERT INTO backup_points (backup_name, description, data_snapshot)
    VALUES (p_name, p_description, v_snapshot)
    RETURNING backup_id INTO v_backup_id;

    RETURN v_backup_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION restore_from_backup(p_backup_id INTEGER)
RETURNS BOOLEAN AS $$
DECLARE
    v_snapshot JSONB;
    v_record JSONB;
BEGIN
    SELECT data_snapshot INTO v_snapshot
    FROM backup_points
    WHERE backup_id = p_backup_id;

    IF v_snapshot IS NULL THEN
        RAISE EXCEPTION 'Backup point % not found', p_backup_id;
    END IF;

    -- Тимчасово вимикаємо користувацькі тригери на books, щоб відновлення не дублювало аудит/версії
    ALTER TABLE books DISABLE TRIGGER USER;

    TRUNCATE TABLE reservations, lendings, books, readers, authors RESTART IDENTITY CASCADE;

    FOR v_record IN SELECT * FROM jsonb_array_elements(v_snapshot->'authors') LOOP
        INSERT INTO authors SELECT * FROM jsonb_populate_record(NULL::authors, v_record);
    END LOOP;

    FOR v_record IN SELECT * FROM jsonb_array_elements(v_snapshot->'readers') LOOP
        INSERT INTO readers SELECT * FROM jsonb_populate_record(NULL::readers, v_record);
    END LOOP;

    FOR v_record IN SELECT * FROM jsonb_array_elements(v_snapshot->'books') LOOP
        INSERT INTO books SELECT * FROM jsonb_populate_record(NULL::books, v_record);
    END LOOP;

    FOR v_record IN SELECT * FROM jsonb_array_elements(v_snapshot->'lendings') LOOP
        INSERT INTO lendings SELECT * FROM jsonb_populate_record(NULL::lendings, v_record);
    END LOOP;

    FOR v_record IN SELECT * FROM jsonb_array_elements(v_snapshot->'reservations') LOOP
        INSERT INTO reservations SELECT * FROM jsonb_populate_record(NULL::reservations, v_record);
    END LOOP;

    -- Синхронізуємо послідовності SERIAL
    PERFORM setval('authors_author_id_seq', COALESCE((SELECT MAX(author_id) FROM authors), 1), (SELECT EXISTS(SELECT 1 FROM authors)));
    PERFORM setval('readers_reader_id_seq', COALESCE((SELECT MAX(reader_id) FROM readers), 1), (SELECT EXISTS(SELECT 1 FROM readers)));
    PERFORM setval('books_book_id_seq', COALESCE((SELECT MAX(book_id) FROM books), 1), (SELECT EXISTS(SELECT 1 FROM books)));
    PERFORM setval('lendings_lending_id_seq', COALESCE((SELECT MAX(lending_id) FROM lendings), 1), (SELECT EXISTS(SELECT 1 FROM lendings)));
    PERFORM setval('reservations_reservation_id_seq', COALESCE((SELECT MAX(reservation_id) FROM reservations), 1), (SELECT EXISTS(SELECT 1 FROM reservations)));

    ALTER TABLE books ENABLE TRIGGER USER;

    RETURN TRUE;
EXCEPTION WHEN OTHERS THEN
    ALTER TABLE books ENABLE TRIGGER USER;
    RAISE EXCEPTION 'Restore failed: %', SQLERRM;
END;
$$ LANGUAGE plpgsql;

-- Створення контрольної точки та перевірка відновлення
SELECT create_backup_point('Before major update', 'Backup before system upgrade') AS backup_id;

UPDATE books SET genre = 'Помилковий жанр' WHERE book_id = 1;
SELECT restore_from_backup(currval('backup_points_backup_id_seq')::INTEGER) AS restored;
SELECT book_id, title, genre FROM books WHERE book_id = 1;

-- ============================================================
-- Крок 6. Інтерфейс перегляду історії змін
-- ============================================================

CREATE OR REPLACE VIEW books_change_history AS
SELECT
    a.log_id,
    a.operation,
    a.record_id AS book_id,
    COALESCE(a.new_data->>'title', a.old_data->>'title') AS title,
    CASE
        WHEN a.operation = 'INSERT' THEN 'Додано нову книгу'
        WHEN a.operation = 'UPDATE' THEN
            'Оновлено: ' ||
            CASE
                WHEN (a.old_data->>'available_copies') IS DISTINCT FROM (a.new_data->>'available_copies')
                THEN 'Доступні примірники: ' || (a.old_data->>'available_copies') || ' -> ' || (a.new_data->>'available_copies')
                ELSE 'Інші поля'
            END
        WHEN a.operation = 'DELETE' THEN 'Видалено книгу'
    END AS change_description,
    a.changed_at,
    a.changed_by
FROM audit_log a
WHERE a.table_name = 'books'
ORDER BY a.changed_at DESC, a.log_id DESC;

CREATE OR REPLACE FUNCTION get_changes_report(
    p_start_date TIMESTAMP,
    p_end_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP
)
RETURNS TABLE (
    change_date DATE,
    total_changes BIGINT,
    inserts BIGINT,
    updates BIGINT,
    deletes BIGINT
) AS $$
BEGIN
    RETURN QUERY
    SELECT
        DATE(changed_at) AS change_date,
        COUNT(*) AS total_changes,
        COUNT(*) FILTER (WHERE operation = 'INSERT') AS inserts,
        COUNT(*) FILTER (WHERE operation = 'UPDATE') AS updates,
        COUNT(*) FILTER (WHERE operation = 'DELETE') AS deletes
    FROM audit_log
    WHERE changed_at BETWEEN p_start_date AND p_end_date
    GROUP BY DATE(changed_at)
    ORDER BY change_date DESC;
END;
$$ LANGUAGE plpgsql;

-- Перегляд історії та звіту змін
GRANT SELECT ON backup_points, books_change_history TO librarian_read, library_admin;
GRANT SELECT ON books_change_history TO librarian_write;

SELECT log_id, operation, book_id, title, change_description, changed_by
FROM books_change_history
LIMIT 10;

SELECT * FROM get_changes_report(CURRENT_DATE - INTERVAL '30 days');
