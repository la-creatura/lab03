-- 00-reset.sql: Очищення бази даних library_lab3 для повторного покрокового виконання в pgAdmin 4
-- Виконуйте цей скрипт перед повторним запуском 01-create-structure.sql

RESET ROLE;

DROP SCHEMA IF EXISTS public CASCADE;
CREATE SCHEMA public;
GRANT ALL ON SCHEMA public TO postgres;
GRANT ALL ON SCHEMA public TO public;

-- Видалення тестових користувачів та ролей (якщо існують)
DROP USER IF EXISTS librarian1;
DROP USER IF EXISTS librarian2;
DROP USER IF EXISTS admin1;
DROP ROLE IF EXISTS librarian_read;
DROP ROLE IF EXISTS librarian_write;
DROP ROLE IF EXISTS library_admin;
