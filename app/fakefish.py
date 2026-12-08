#!/usr/bin/env python3
# coding=utf-8

import flask
import json
import os
import re
import requests
import subprocess
import argparse
import base64
import sys
from datetime import datetime
from requests.packages.urllib3.exceptions import InsecureRequestWarning
requests.packages.urllib3.disable_warnings(InsecureRequestWarning)

app = flask.Flask(__name__)

@app.before_request
def validate_credentials():
    valid_username = app.config.get('VALID_USERNAME')
    valid_password = app.config.get('VALID_PASSWORD')
    if valid_username is None and valid_password is None:
        return None
    auth = flask.request.headers.get('Authorization', None)
    if auth is None or not auth.startswith('Basic '):
        return flask.Response(
            'Authentication required', 401,
            {'WWW-Authenticate': 'Basic realm="FakeFish"'})
    try:
        encoded_creds = auth.split(' ', 1)[1]
        decoded_creds = base64.b64decode(encoded_creds).decode('utf-8')
        username, password = decoded_creds.split(':', 1)
    except Exception:
        return flask.Response(
            'Invalid authentication header', 401,
            {'WWW-Authenticate': 'Basic realm="FakeFish"'})
    if username != valid_username or password != valid_password:
        return flask.Response(
            'Invalid credentials', 401,
            {'WWW-Authenticate': 'Basic realm="FakeFish"'})
    return None

# A script that exits with this code says: the device rejected the caller's user name or
# password. FakeFish then answers 401 instead of a generic failure, so the client knows.
AUTH_EXIT_CODE = 3

def script_failed(error, message, status):
    if isinstance(error, subprocess.CalledProcessError) and error.returncode == AUTH_EXIT_CODE:
        return flask.Response(
            'The device rejected the credentials', 401,
            {'WWW-Authenticate': 'Basic realm="FakeFish"'})
    return (message, status)

@app.route('/redfish/v1/')
def root_resource():
    return flask.render_template('root.json')

@app.route('/redfish/v1/Managers')
def manager_collection_resource():
    return flask.render_template('managers.json')

@app.route('/redfish/v1/Systems')
def system_collection_resource():
    return flask.render_template('systems.json')

@app.route('/redfish/v1/Systems/1', methods=['GET', 'PATCH'])
def system_resource():
    username, password = get_credentials(flask.request)
    global bmc_ip
    global power_state
    global boot_mode
    if flask.request.method == 'GET':
       # PATCH(tnf): always report the real power state from the BMC instead of
       # an in-memory guess. A stale "Off" would let a fence 'off' succeed
       # without touching a node that was powered on out-of-band (split-brain).
       try:
           power_state = query_power_state(username, password)
       except ValueError as e:
           return (str(e), 400)
       except (subprocess.CalledProcessError, subprocess.TimeoutExpired, RuntimeError) as e:
           app.logger.error('status.sh failed: %s', e)
           return script_failed(e, 'Failed to query power state from BMC', 503)
       return flask.render_template(
           'fake_system.json',
           power_state=power_state,
           boot_mode=boot_mode,
        )
    else:
       app.logger.info('patch request') 
       boot = (flask.request.get_json(silent=True) or {}).get('Boot')
       if not boot:
           return ('PATCH only works for Boot'), 400
       if boot:
           target = boot.get('BootSourceOverrideTarget')
           mode = boot.get('BootSourceOverrideMode')
           if not target and not mode:
               return ('Missing the BootSourceOverrideTarget and/or '
                       'BootSourceOverrideMode element', 400)
           else:
               # PATCH(tnf): pass BootSourceOverrideMode to the script as BOOT_MODE so a
               # Legacy override does not get forced to EFI. Without a mode, use the last
               # one requested (default FAKEFISH_DEFAULT_BOOT_MODE, UEFI).
               if mode is not None and mode not in ('UEFI', 'Legacy'):
                   return ('Unsupported BootSourceOverrideMode: %s' % mode, 400)
               use_mode = mode or boot_mode
               app.logger.info('Running script that sets boot from VirtualCD once (%s)', use_mode)
               try:
                   my_env = set_env_vars(bmc_ip, username, password)
                   my_env['BOOT_MODE'] = use_mode
                   subprocess.check_call(['custom_scripts/bootfromcdonce.sh'], env=my_env,
                                         timeout=SCRIPT_TIMEOUT)
               except ValueError as e:
                   return (str(e), 400)
               except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
                   app.logger.error('bootfromcdonce.sh failed: %s', e)
                   return script_failed(e, 'Failed to set boot from virtualcd once', 400)
               boot_mode = use_mode
               return '', 204

@app.route('/redfish/v1/Systems/1/EthernetInterfaces', methods=['GET'])
def manage_interfaces():
    return flask.render_template('fake_interfaces.json')

@app.route('/redfish/v1/Managers/1', methods=['GET'])
def manager_resource():
    return flask.render_template(
           'fake_manager.json',
           date_time=datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%S+00:00'),
        )

@app.route('/redfish/v1/Systems/1/Actions/ComputerSystem.Reset',
           methods=['POST'])
def system_reset_action():
    global bmc_ip
    username, password = get_credentials(flask.request)
    reset_type = (flask.request.get_json(silent=True) or {}).get('ResetType')
    global power_state
    # PATCH(tnf): map every ResetType explicitly. Upstream treated anything
    # other than 'On' (including restarts and typos) as power-off.
    actions = {
        'On': ('poweron.sh', 'On'),
        'ForceOn': ('poweron.sh', 'On'),
        'ForceOff': ('poweroff.sh', 'Off'),
        'GracefulShutdown': ('gracefulshutdown.sh', None),
        'ForceRestart': ('restart.sh', 'On'),
        'GracefulRestart': ('restart.sh', 'On'),
        'PowerCycle': ('restart.sh', 'On'),
    }
    if reset_type not in actions:
        return ('Unsupported ResetType: %s' % reset_type, 400)
    script, new_state = actions[reset_type]
    app.logger.info('ResetType %s -> custom_scripts/%s', reset_type, script)
    try:
        my_env = set_env_vars(bmc_ip, username, password)
        subprocess.check_call(['custom_scripts/' + script], env=my_env, timeout=SCRIPT_TIMEOUT)
    except ValueError as e:
        return (str(e), 400)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
        app.logger.error('%s failed: %s', script, e)
        return script_failed(e, 'Failed to execute %s' % reset_type, 400)
    if new_state:
        power_state = new_state

    return '', 204


@app.route('/redfish/v1/Managers/1/VirtualMedia', methods=['GET'])
def virtualmedia_collection_resource():
    return flask.render_template('virtualmedias.json')

@app.route('/redfish/v1/Managers/1/VirtualMedia/Cd', methods=['GET'])
def virtualmedia_cd_resource():
    global inserted
    global image_url
    # Ask the device what is attached when the provider can tell (custom_scripts/mediastatus.sh).
    # The values kept in memory are lost on a restart and miss changes made on the device itself.
    if MEDIA_STATE == 'device' and os.path.exists(MEDIA_STATUS_SCRIPT):
        username, password = get_credentials(flask.request)
        try:
            my_env = set_env_vars(bmc_ip, username, password)
            out = subprocess.check_output([MEDIA_STATUS_SCRIPT], env=my_env,
                                          timeout=SCRIPT_TIMEOUT).decode().strip()
        except ValueError as e:
            return (str(e), 400)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            app.logger.error('mediastatus.sh failed: %s', e)
            if isinstance(e, subprocess.CalledProcessError) and e.returncode == AUTH_EXIT_CODE:
                return script_failed(e, '', 401)
            # Any other failure: answer with what this process remembers rather than fail the GET.
            out = None
        if out is not None:
            on_device = out.splitlines()[0].strip() if out else ''
            if not on_device:
                inserted = False
                image_url = ''
            else:
                # Keep the URL the caller inserted while the device still has something attached;
                # otherwise report what the device calls it.
                if not (inserted and image_url):
                    image_url = on_device
                inserted = True
    return flask.render_template(
        'virtualmedia_cd.json',
        inserted=inserted,
        image_url=image_url,
        )

@app.route('/redfish/v1/Managers/1/VirtualMedia/Cd/Actions/VirtualMedia.InsertMedia',
          methods=['POST'])
def virtualmedia_insert():
    global bmc_ip
    username, password = get_credentials(flask.request)
    image = (flask.request.get_json(silent=True) or {}).get('Image')
    if not image:
        return('POST only works for Image'), 400
    if not re.match(r'^https?://[a-zA-Z0-9._~:/?#@&+,;=%-]+$', image):
        return ('Invalid Image URL'), 400
    else:
        global inserted
        global image_url
        app.logger.info('Running script that mounts cd with iso %s', image)
        try:
            my_env = set_env_vars(bmc_ip, username, password)
            # PATCH(tnf): mountcd.sh downloads the ISO and copies it to NFS, so allow it more time,
            # and only record the media as inserted once the BMC has attached it.
            subprocess.check_call(['custom_scripts/mountcd.sh', image], env=my_env,
                                  timeout=MEDIA_SCRIPT_TIMEOUT)
        except ValueError as e:
            return (str(e), 400)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            app.logger.error('mountcd.sh failed: %s', e)
            return script_failed(e, 'Failed to mount virtualcd', 400)
        inserted = True
        image_url = image
        return '', 204

@app.route('/redfish/v1/Managers/1/VirtualMedia/Cd/Actions/VirtualMedia.EjectMedia',
          methods=['POST'])
def virtualmedia_eject():
    global bmc_ip
    global inserted
    global image_url
    username, password = get_credentials(flask.request)
    app.logger.info('Running script that unmounts cd')
    try:
        my_env = set_env_vars(bmc_ip, username, password)
        subprocess.check_call(['custom_scripts/unmountcd.sh'], env=my_env,
                              timeout=MEDIA_SCRIPT_TIMEOUT)
    except ValueError as e:
        return (str(e), 400)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
        app.logger.error('unmountcd.sh failed: %s', e)
        return script_failed(e, 'Failed to unmount virtualcd', 400)
    # PATCH(tnf): only clear the state once the BMC has actually stopped the virtual CD.
    inserted = False
    image_url = ''
    return '', 204


def get_credentials(flask_request):
    auth = flask_request.headers.get('Authorization', None)
    username = ''
    password = ''
    if auth is not None and auth.startswith('Basic '):
        # A header that cannot be decoded is the caller's mistake: 401, not a 500.
        try:
            encoded_creds = auth.split(' ', 1)[1]
            decoded_creds = base64.b64decode(encoded_creds, validate=True).decode('utf-8')
            username, password = decoded_creds.split(':', 1)
        except Exception:
            flask.abort(flask.Response('Invalid authentication header', 401,
                                       {'WWW-Authenticate': 'Basic realm="FakeFish"'}))
    app.logger.debug('Returning credentials')
    app.logger.debug('Username: ' + username + ', password: ****')
    return username, password

# Seconds allowed for power, status and boot scripts. Raise it for providers whose power-on
# script also plays a boot-menu key macro (FAKEFISH_SCRIPT_TIMEOUT=180).
SCRIPT_TIMEOUT = int(os.environ.get('FAKEFISH_SCRIPT_TIMEOUT', '60'))
# PATCH(tnf): mountcd.sh downloads a ~1 GB ISO and copies it to NFS.
MEDIA_SCRIPT_TIMEOUT = int(os.environ.get('FAKEFISH_MEDIA_TIMEOUT', '1800'))
# Optional ninth script: prints what is attached as the virtual CD (one line), or nothing.
# FAKEFISH_MEDIA_STATE=memory skips it and reports what this process last inserted.
MEDIA_STATUS_SCRIPT = 'custom_scripts/mediastatus.sh'
MEDIA_STATE = os.environ.get('FAKEFISH_MEDIA_STATE', 'device')


def query_power_state(username, password):
    """PATCH(tnf): ask the real BMC via custom_scripts/status.sh (prints On|Off)."""
    my_env = set_env_vars(bmc_ip, username, password)
    out = subprocess.check_output(['custom_scripts/status.sh'], env=my_env,
                                  timeout=SCRIPT_TIMEOUT).decode().strip()
    if out not in ('On', 'Off'):
        raise RuntimeError('status.sh returned unexpected output: %r' % out)
    return out


def set_env_vars(bmc_endpoint, username, password):
    for name, value in [('username', username), ('password', password)]:
        if any(ord(c) < 32 or ord(c) == 127 for c in value):
            raise ValueError(
                'BMC %s contains invalid characters (control characters '
                'are not allowed)' % name)
    my_env = os.environ.copy()
    my_env["BMC_ENDPOINT"] = bmc_endpoint
    my_env["BMC_USERNAME"] = username
    my_env["BMC_PASSWORD"] = password
    return my_env

def run(port, debug, tls_mode, cert_file, key_file):
    """

    """
    if tls_mode == 'adhoc':
        app.run(host='::', port=port, debug=debug, ssl_context='adhoc')
    elif tls_mode == 'disabled':
        app.run(host='::', port=port, debug=debug)
    else:
        if os.path.exists(cert_file) and os.path.exists(key_file):
            app.run(host='::', port=port, debug=debug, ssl_context=(cert_file, key_file))
        else:
            app.logger.error('%s or %s not found.', cert_file, key_file)
            exit()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='FakeFish, an experimental RedFish proxy that calls shell scripts for executing hardware actions.')
    parser.add_argument('--tls-mode', type=str, choices=['adhoc', 'self-signed', 'disabled'], default='adhoc', help='Configures TLS mode. \
                        \'self-signed\' mode expects users to configure a cert and a key files. (default: %(default)s)')
    parser.add_argument('--cert-file', type=str, default='./cert.pem', help='Path to the certificate public key file. (default: %(default)s)')
    parser.add_argument('--key-file', type=str, default='./cert.key', help='Path to the certificate private key file. (default: %(default)s)')
    parser.add_argument('-r', '--remote-bmc', type=str, required=True, help='The BMC IP this FakeFish instance will connect to. e.g: 192.168.1.10')
    parser.add_argument('-p','--listen-port', type=int, required=False, default=9000, help='The port where this FakeFish instance will listen for connections.')
    parser.add_argument('--debug', action='store_true')
    parser.add_argument('--validate-credentials', type=str, default=None,
                        help='Path to a file containing username:password for credential validation. '
                             'When set, FakeFish will validate incoming Basic Auth credentials against '
                             'the ones stored in this file before processing any request. '
                             'This is meant for backends that do not validate credentials themselves '
                             '(e.g. KubeVirt, which relies on a KUBECONFIG file). For backends that '
                             'forward credentials to a real BMC (e.g. Dell, Supermicro, HPE), the BMC '
                             'already validates credentials, so this option is not needed, and if set, will cause issues.')
    args = parser.parse_args()

    bmc_ip = args.remote_bmc
    port = args.listen_port
    debug = args.debug
    tls_mode = args.tls_mode
    cert_file = args.cert_file
    key_file = args.key_file

    # Load and cache credentials if --validate-credentials is set
    valid_username = None
    valid_password = None
    if args.validate_credentials:
        creds_path = args.validate_credentials
        if not os.path.exists(creds_path):
            print('ERROR: Credentials file not found: %s' % creds_path, file=sys.stderr)
            sys.exit(1)
        with open(creds_path, 'r') as f:
            creds_line = f.readline().strip()
        valid_username, sep, valid_password = creds_line.partition(':')
        if not sep or not valid_username or not valid_password:
            print('ERROR: Invalid credentials file format. Expected non-empty username:password', file=sys.stderr)
            sys.exit(1)
        app.logger.info('Credential validation enabled from file: %s', creds_path)

    app.config['VALID_USERNAME'] = valid_username
    app.config['VALID_PASSWORD'] = valid_password

    inserted = False
    image_url = ''
    power_state = 'On'
    boot_mode = os.environ.get('FAKEFISH_DEFAULT_BOOT_MODE', 'UEFI')
    if boot_mode not in ('UEFI', 'Legacy'):
        print('ERROR: FAKEFISH_DEFAULT_BOOT_MODE must be UEFI or Legacy', file=sys.stderr)
        sys.exit(1)
    run(port, debug, tls_mode, cert_file, key_file)
