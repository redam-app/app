<?php

declare(strict_types=1);

namespace App\Models\Process;

use Symfony\Component\Console\Output\OutputInterface;

/**
 * @author      Andreas Knollmann
 * @copyright   2014-2026 Softwareentwicklung Andreas Knollmann
 * @license     http://www.opensource.org/licenses/mit-license.php MIT
 */
class OptimizeSettings extends Base
{
    /**
     * @param array<int, string> $servers
     */
    public function execute(
        OutputInterface $output,
        array $servers,
        ?string $rootUser,
        ?string $rootPassword,
        int $interval,
        ?string $memory,
        int $memoryShare,
        bool $apply,
        ?string $configFile
    ): void {
        $databaseServer = sprintf('database:%s', count($servers) > 0 ? implode(',', $servers) : 'all');

        $parameters = [
            'interval' => strval($interval),
            'memoryShare' => strval($memoryShare),
            'apply' => $apply,
        ];

        if (null !== $rootUser && '' !== $rootUser) {
            $parameters['databaseRootUser'] = $rootUser;
        }

        if (null !== $rootPassword && '' !== $rootPassword) {
            $parameters['databaseRootPassword'] = $rootPassword;
        }

        if (null !== $memory && '' !== $memory) {
            $parameters['memory'] = $memory;
        }

        if (null !== $configFile && '' !== $configFile) {
            $parameters['configFile'] = $configFile;
        }

        $this->run(
            $output,
            'optimize-settings.sh',
            ['databaseType', 'databaseVersion'],
            [$databaseServer],
            $parameters
        );
    }
}
