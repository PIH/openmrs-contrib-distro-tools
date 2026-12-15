-- GROUP_CONCAT below builds one ALTER per table: the 1024-character default would cut a table with
-- many zero-default columns short.
SET SESSION group_concat_max_len = 1048576;
DROP PROCEDURE IF EXISTS drop_zero_date_defaults;
DELIMITER //
CREATE PROCEDURE drop_zero_date_defaults()
BEGIN
    DECLARE done INT DEFAULT 0;
    DECLARE stmt TEXT;
    DECLARE cur CURSOR FOR
        SELECT CONCAT('ALTER TABLE `', c.table_name, '` ',
                      GROUP_CONCAT('ALTER COLUMN `', c.column_name, '` DROP DEFAULT'
                                   ORDER BY c.ordinal_position SEPARATOR ', '))
          FROM information_schema.columns c
          JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
         WHERE c.table_schema = DATABASE() AND t.table_type = 'BASE TABLE'
           AND c.data_type IN ('date', 'datetime', 'timestamp')
           AND c.column_default REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
           AND (SUBSTRING(c.column_default, 6, 2) = '00' OR SUBSTRING(c.column_default, 9, 2) = '00')
         GROUP BY c.table_name
         ORDER BY c.table_name;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = 1;
    OPEN cur;
    fix: LOOP
        FETCH cur INTO stmt;
        IF done THEN LEAVE fix; END IF;
        SELECT stmt AS running;
        SET @stmt = stmt;
        PREPARE s FROM @stmt;
        EXECUTE s;
        DEALLOCATE PREPARE s;
    END LOOP;
    CLOSE cur;
END //
DELIMITER ;
CALL drop_zero_date_defaults();
DROP PROCEDURE drop_zero_date_defaults;
