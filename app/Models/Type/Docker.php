<?php

declare(strict_types=1);

namespace App\Models\Type;

use App\Exceptions\ScriptException;
use App\Models\Config;
use App\Services\Command;
use App\Services\Path;
use App\Services\Server;
use FeWeDev\Base\Arrays;
use FeWeDev\Base\Variables;
use Symfony\Component\Console\Output\OutputInterface;

/**
 * Runs scripts inside a Docker container of the host Redam runs on: copies them into the container with "docker cp" and
 * executes them with "docker exec". The server section names the container ("container") and optionally the user that
 * runs the scripts in it ("user").
 *
 * @author      Andreas Knollmann
 * @copyright   2014-2026 Softwareentwicklung Andreas Knollmann
 * @license     http://www.opensource.org/licenses/mit-license.php MIT
 */
class Docker implements Type
{
    private const string CONTAINER_PATH = '/tmp';

    public function __construct(
        protected Variables $variables,
        protected Arrays $arrays,
        protected Config $config,
        protected Server $server,
        protected Path $path,
        protected Command $command
    ) {}

    public function run(
        OutputInterface $output,
        string $serverName,
        string $command,
        array $parameters,
        array $fileUploadParameters,
        array $fileDownloadParameters,
        bool $isQuiet
    ): string {
        $shell = $this->server->getShell($serverName);

        $parameterScriptPath = sprintf(
            '%s%s%s%s%s%s%s',
            $this->path->getBasePath(),
            DIRECTORY_SEPARATOR,
            'scripts',
            DIRECTORY_SEPARATOR,
            $shell,
            DIRECTORY_SEPARATOR,
            'prepare-parameters.sh'
        );

        $this->copyFileToContainer(
            $output,
            $serverName,
            $parameterScriptPath,
            $this->getContainerFileName('prepare-parameters.sh'),
            $isQuiet
        );

        $this->copyFileToContainer(
            $output,
            $serverName,
            $command,
            $this->getContainerFileName(basename($command)),
            $isQuiet
        );

        foreach ($fileUploadParameters as $fileParameter) {
            $file = $this->arrays->getValue($parameters, $fileParameter);

            if (!$this->variables->isEmpty($file)) {
                $file = $this->variables->stringValue($file);

                if (file_exists($file)) {
                    $this->copyFileToContainer(
                        $output,
                        $serverName,
                        $file,
                        $this->getContainerFileName(basename($file)),
                        $isQuiet
                    );

                    $parameters[$fileParameter] = $this->getContainerFileName(basename($file));
                }
            }
        }

        $fileDownloads = [];

        foreach ($fileDownloadParameters as $fileParameter) {
            $file = $this->arrays->getValue($parameters, $fileParameter);

            if (!$this->variables->isEmpty($file)) {
                $file = $this->variables->stringValue($file);

                $parameters[$fileParameter] = $this->getContainerFileName(basename($file));

                $fileDownloads[$this->getContainerFileName(basename($file))] = $file;
            }
        }

        $scriptCommand = $this->command->completeCommand(
            sprintf('%s %s', $shell, $this->getContainerFileName(basename($command))),
            $parameters
        );

        $dockerCommand = sprintf('%s %s', $this->getExecPrefix($serverName), $scriptCommand);

        if (!$isQuiet) {
            $output->writeln(sprintf('Executing: %s', $dockerCommand));
        }

        [$exitCode, $scriptOutput] = $this->command->process($dockerCommand, $isQuiet);

        if (0 !== $exitCode) {
            throw new ScriptException(sprintf('Error while executing script: %s', $dockerCommand));
        }

        if (!is_string($scriptOutput)) {
            throw new ScriptException(sprintf('Invalid script output: %s', $scriptOutput));
        }

        foreach ($fileDownloads as $containerFileName => $localFileName) {
            $this->download($output, $serverName, $containerFileName, $localFileName, $isQuiet);
        }

        return $scriptOutput;
    }

    public function execute(OutputInterface $output, string $serverName, string $command, bool $isQuiet): string
    {
        $dockerCommand = sprintf(
            '%s %s -c %s',
            $this->getExecPrefix($serverName),
            $this->server->getShell($serverName),
            escapeshellarg($command)
        );

        if (!$isQuiet) {
            $output->writeln(sprintf('Executing: %s', $dockerCommand));
        }

        [$exitCode, $commandOutput] = $this->command->process($dockerCommand, $isQuiet);

        if (0 !== $exitCode) {
            throw new ScriptException(sprintf('Error while executing command: %s', $command));
        }

        if (!is_string($commandOutput)) {
            throw new ScriptException(sprintf('Invalid command output: %s', $commandOutput));
        }

        return $commandOutput;
    }

    public function download(
        OutputInterface $output,
        string $serverName,
        string $serverFileName,
        string $localFileName,
        bool $isQuiet
    ): void {
        if (!file_exists(dirname($localFileName))) {
            if (!$isQuiet) {
                $output->writeln(sprintf('Creating directory: %s', dirname($localFileName)));
            }

            mkdir(dirname($localFileName), 0755, true);
        }

        $container = $this->getContainer($serverName);

        if (!$isQuiet) {
            $output->writeln(sprintf('Copying file from: %s:%s to: %s', $container, $serverFileName, $localFileName));
        }

        $this->processDockerCommand(
            sprintf(
                'docker cp %s %s',
                escapeshellarg(sprintf('%s:%s', $container, $serverFileName)),
                escapeshellarg($localFileName)
            )
        );
    }

    public function upload(
        OutputInterface $output,
        string $serverName,
        string $localFileName,
        string $serverFileName,
        bool $isQuiet
    ): void {
        $this->copyFileToContainer($output, $serverName, $localFileName, $serverFileName, $isQuiet);
    }

    public function delete(OutputInterface $output, string $serverName, string $serverFileName, bool $isQuiet): void
    {
        if (!$isQuiet) {
            $output->writeln(
                sprintf('Deleting file at: %s:%s', $this->getContainer($serverName), $serverFileName)
            );
        }

        $this->processDockerCommand(
            sprintf('%s rm -f %s', $this->getExecPrefix($serverName), escapeshellarg($serverFileName))
        );
    }

    private function copyFileToContainer(
        OutputInterface $output,
        string $serverName,
        string $filePath,
        string $containerFileName,
        bool $isQuiet
    ): void {
        if (!file_exists($filePath)) {
            throw new ScriptException(sprintf('Local file not found: %s', $filePath));
        }

        $container = $this->getContainer($serverName);

        if (!$isQuiet) {
            $output->writeln(sprintf('Copying file from: %s to: %s:%s', $filePath, $container, $containerFileName));
        }

        $this->processDockerCommand(
            sprintf(
                'docker cp %s %s',
                escapeshellarg($filePath),
                escapeshellarg(sprintf('%s:%s', $container, $containerFileName))
            )
        );
    }

    /**
     * Runs a copy or delete command whose output is only of interest when it fails.
     */
    private function processDockerCommand(string $dockerCommand): void
    {
        [$exitCode] = $this->command->process($dockerCommand, true);

        if (0 !== $exitCode) {
            throw new ScriptException(sprintf('Error while executing command: %s', $dockerCommand));
        }
    }

    private function getExecPrefix(string $serverName): string
    {
        $user = $this->config->value($serverName, 'user');

        return sprintf(
            'docker exec%s -w %s %s',
            $this->variables->isEmpty($user) ? '' : sprintf(' -u %s', escapeshellarg($this->variables->stringValue($user))),
            self::CONTAINER_PATH,
            escapeshellarg($this->getContainer($serverName))
        );
    }

    private function getContainer(string $serverName): string
    {
        return $this->config->requiredValue($serverName, 'container');
    }

    private function getContainerFileName(string $fileName): string
    {
        return sprintf('%s/%s', self::CONTAINER_PATH, $fileName);
    }
}
