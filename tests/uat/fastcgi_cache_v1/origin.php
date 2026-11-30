<?php
header('Content-Type: text/plain');
printf("%s uid=%d %s\n", trim(file_get_contents(__DIR__ . '/version')), posix_geteuid(), $_SERVER['REQUEST_URI']);
