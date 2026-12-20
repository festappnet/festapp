"""Encrypted, cold snapshots of the standalone database and provider configuration."""

import json
import subprocess
import tarfile


def volume_command(state, *, readonly=False):
    mode = ':ro' if readonly else ''
    return [
        'docker', 'run', '--rm', '-i', '--network', 'none',
        '-v', f"{state['project']}_data:/snapshot/data{mode}",
        '-v', f"{state['project']}_db-config:/snapshot/db-config{mode}",
    ]


def backup(state, state_file, output, recipient):
    for suffix in ('data', 'db-config'):
        subprocess.run(
            ['docker', 'volume', 'inspect', f"{state['project']}_{suffix}"],
            check=True, stdout=subprocess.DEVNULL,
        )
    command = [
        *volume_command(state, readonly=True), '-v',
        f'{state_file.resolve()}:/snapshot/instance.json:ro',
        '--entrypoint', 'tar', state['dbImage'], '-czf', '-', '-C', '/snapshot',
        'instance.json', 'data', 'db-config',
    ]
    with output.open('xb') as destination:
        try:
            with subprocess.Popen(command, stdout=subprocess.PIPE) as archive:
                result = subprocess.run(['age', '-r', recipient], stdin=archive.stdout, stdout=destination)
                archive.stdout.close()
                if result.returncode or archive.wait():
                    raise RuntimeError('Encrypted backup did not complete.')
        except BaseException:
            output.unlink()
            raise


def read_instance(backup_file, identity):
    # The first member is the small instance record. Validate the full encrypted
    # stream separately while restoring into new volumes.
    decrypt = ['age', '-d', '-i', str(identity), str(backup_file)]
    with subprocess.Popen(decrypt, stdout=subprocess.PIPE) as age:
        try:
            with tarfile.open(fileobj=age.stdout, mode='r|gz') as archive:
                member = archive.next()
                if not member or member.name != 'instance.json' or not member.isfile() or member.size > 16384:
                    raise ValueError('Backup is missing its expected instance record.')
                return json.load(archive.extractfile(member))
        finally:
            age.stdout.close()
            if age.poll() is None:
                age.terminate()


def restore(state, backup_file, identity):
    # Only feed trusted backups into a networkless helper with the two empty
    # target volumes mounted. No host files or Docker socket are mounted.
    decrypt = ['age', '-d', '-i', str(identity), str(backup_file)]
    command = [
        *volume_command(state), '--entrypoint', 'tar', state['dbImage'],
        '-xzf', '-', '-C', '/snapshot', 'data', 'db-config',
    ]
    with subprocess.Popen(decrypt, stdout=subprocess.PIPE) as age:
        result = subprocess.run(command, stdin=age.stdout)
        age.stdout.close()
        if result.returncode or age.wait():
            raise RuntimeError('Restore failed. Purge only this new target before retrying.')
