-- Exactly the grants the README asks for, so the tests catch a missing one
CREATE USER 'backup'@'%' IDENTIFIED BY 'backuppw';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON app_production.* TO 'backup'@'%';
GRANT SHOW_ROUTINE, REPLICATION SLAVE, REPLICATION CLIENT, RELOAD ON *.* TO 'backup'@'%';
