<?php

declare(strict_types=1);

/**
 * Creates the SQLite database next to this script (data.sqlite) with one
 * `users` table and a few seed rows. Run it again any time you want a
 * clean database: it drops and recreates the table.
 *
 *     php examples/quickstart-php/seed.php
 *
 * The real adapter config points its `main` host at this file, so the
 * page, the seed script and the adapter all share the same database.
 */

$dbFile = __DIR__ . DIRECTORY_SEPARATOR . 'data.sqlite';

$db = new PDO('sqlite:' . $dbFile);
$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);

$db->exec('DROP TABLE IF EXISTS users');
$db->exec(
    'CREATE TABLE users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        age INTEGER NOT NULL,
        status TEXT NOT NULL DEFAULT \'active\',
        created_at TEXT NOT NULL
    )'
);

$insert = $db->prepare(
    'INSERT INTO users (name, age, status, created_at) VALUES (?, ?, ?, ?)'
);
$seed = [
    ['Ada', 36, 'active', '2024-01-01'],
    ['Grace', 33, 'active', '2024-01-02'],
    ['Linus', 54, 'active', '2024-01-03'],
    ['Margaret', 45, 'inactive', '2024-01-04'],
    ['Alan', 41, 'active', '2024-01-05'],
];
foreach ($seed as $row) {
    $insert->execute($row);
}

echo 'Seeded ' . $dbFile . ' (' . count($seed) . " users)\n";
