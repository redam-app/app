<?php

declare(strict_types=1);

namespace App\Commands;

use App\Exceptions\InputOptionException;
use Illuminate\Contracts\Container\BindingResolutionException;

/**
 * @author      Andreas Knollmann
 * @copyright   2014-2026 Softwareentwicklung Andreas Knollmann
 * @license     http://www.opensource.org/licenses/mit-license.php MIT
 */
class OptimizeSettings extends Server
{
    protected function getCommandName(): string
    {
        return 'optimize-settings';
    }

    protected function getCommandDescription(): string
    {
        return 'Check the server settings against the workload and the system limits, and optionally apply better ones';
    }

    protected function getServerCommandParameters(): array
    {
        return [
            $this->prepareInputOption(
                'rootUser',
                'User with the privileges to read all table sizes and to change settings (default: database user)'
            ),
            $this->prepareInputOption('rootPassword', 'Password of that user'),
            $this->prepareDefaultInputOption(
                'interval',
                0,
                'Seconds to measure the current workload, 0 uses the counters since the server start'
            ),
            $this->prepareInputOption(
                'memory',
                'Memory available to the database server, e.g. 4G (default: detected, required for remote servers)'
            ),
            $this->prepareDefaultInputOption(
                'memoryShare',
                75,
                'Percent of that memory the database server may use, lower it if other services run on the system'
            ),
            $this->prepareInputFlag('apply', 'Apply the recommended settings'),
            $this->prepareInputOption(
                'configFile',
                'Option file on the database system to write the settings to, e.g. /etc/mysql/conf.d/99-redam.cnf '
                .'(used where settings cannot be persisted with SET PERSIST)'
            ),
        ];
    }

    /**
     * @param array<int, string> $servers
     *
     * @throws BindingResolutionException
     */
    protected function executeServerCommand(array $servers): int
    {
        $rootUser = $this->getOption('rootUser');
        $rootPassword = $this->getOption('rootPassword');
        $interval = $this->getRequiredOption('interval', 'No interval specified!');
        $memory = $this->getOption('memory');
        $memoryShare = $this->getRequiredOption('memoryShare', 'No memory share specified!');
        $apply = $this->getFlag('apply');
        $configFile = $this->getOption('configFile');

        if (!ctype_digit($interval)) {
            throw new InputOptionException(sprintf('Invalid interval specified: %s', $interval));
        }

        if (!ctype_digit($memoryShare) || intval($memoryShare) < 10 || intval($memoryShare) > 95) {
            throw new InputOptionException(sprintf('Invalid memory share specified (10-95): %s', $memoryShare));
        }

        if (null !== $memory && 1 !== preg_match('/^[0-9]+[KMGT]?$/i', $memory)) {
            throw new InputOptionException(sprintf('Invalid memory specified: %s', $memory));
        }

        $process = $this->app->make(\App\Models\Process\OptimizeSettings::class);

        $process->execute(
            $this->getOutput(),
            $servers,
            $rootUser,
            $rootPassword,
            intval($interval),
            $memory,
            intval($memoryShare),
            $apply,
            $configFile
        );

        return self::SUCCESS;
    }
}
