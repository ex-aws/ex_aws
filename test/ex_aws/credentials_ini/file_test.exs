defmodule ExAws.CredentialsIni.File.FileTest do
  use ExUnit.Case, async: true

  test "credentials file is parsed" do
    example_credentials = """
    [default]
    aws_access_key_id     = TESTKEYID
    aws_secret_access_key = TESTSECRET
    aws_session_token     = TESTTOKEN
    """

    credentials =
      ExAws.CredentialsIni.File.parse_ini_file({:ok, example_credentials}, "default")
      |> ExAws.CredentialsIni.File.replace_token_key()

    assert credentials.access_key_id == "TESTKEYID"
    assert credentials.secret_access_key == "TESTSECRET"
    assert credentials.security_token == "TESTTOKEN"
  end

  test "config file is parsed with sso config" do
    example_config = """
    [default]
    sso_start_url = https://start.us-gov-home.awsapps.com/directory/somecompany
    sso_region = us-gov-west-1
    sso_account_id = 123456789101
    sso_role_name = SomeRole
    region = us-gov-west-1
    output = json
    """

    config = ExAws.CredentialsIni.File.parse_ini_file({:ok, example_config}, "default")

    assert config.sso_start_url == "https://start.us-gov-home.awsapps.com/directory/somecompany"
    assert config.sso_region == "us-gov-west-1"
    assert config.sso_account_id == "123456789101"
    assert config.sso_role_name == "SomeRole"
  end

  test "config file is parsed with sso config that uses sso_session" do
    example_config = """
    [sso-session somecompany]
    sso_start_url = https://start.us-gov-home.awsapps.com/directory/somecompany
    sso_region = us-gov-west-1

    [default]
    sso_session = somecompany
    sso_account_id = 123456789101
    sso_role_name = SomeRole
    region = us-gov-west-1
    output = json
    """

    config = ExAws.CredentialsIni.File.parse_ini_file({:ok, example_config}, "default")

    assert config.sso_session == "somecompany"
    assert config.sso_start_url == "https://start.us-gov-home.awsapps.com/directory/somecompany"
    assert config.sso_region == "us-gov-west-1"
    assert config.sso_account_id == "123456789101"
    assert config.sso_role_name == "SomeRole"
  end

  test "config file is parsed with non-default sso config profile that uses sso_session" do
    example_config = """
    [sso-session somecompany]
    sso_start_url = https://start.us-gov-home.awsapps.com/directory/somecompany
    sso_region = us-gov-west-1

    [profile somecompany]
    sso_session = somecompany
    sso_account_id = 123456789101
    sso_role_name = SomeRole
    region = us-gov-west-1
    output = json
    """

    config = ExAws.CredentialsIni.File.parse_ini_file({:ok, example_config}, "somecompany")

    assert config.sso_session == "somecompany"
    assert config.sso_start_url == "https://start.us-gov-home.awsapps.com/directory/somecompany"
    assert config.sso_region == "us-gov-west-1"
    assert config.sso_account_id == "123456789101"
    assert config.sso_role_name == "SomeRole"
  end

  test "{:system} in profile name gets dynamic profile name" do
    System.put_env("AWS_PROFILE", "custom-profile")

    example_credentials = """
    [custom-profile]
    aws_access_key_id     = TESTKEYID
    aws_secret_access_key = TESTSECRET
    aws_session_token     = TESTTOKEN
    """

    credentials =
      ExAws.CredentialsIni.File.parse_ini_file({:ok, example_credentials}, :system)
      |> ExAws.CredentialsIni.File.replace_token_key()

    assert credentials.access_key_id == "TESTKEYID"
    assert credentials.secret_access_key == "TESTSECRET"
    assert credentials.security_token == "TESTTOKEN"
  end

  test "{:system} in profile name gets dynamic profile name using sso config" do
    System.put_env("AWS_PROFILE", "custom-profile")

    example_credentials = """
    [sso-session somecompany]
    sso_start_url = https://start.us-gov-home.awsapps.com/directory/somecompany
    sso_region = us-gov-west-1

    [profile custom-profile]
    sso_session = somecompany
    sso_account_id = 123456789101
    sso_role_name = SomeRole
    region = us-gov-west-1
    output = json
    """

    credentials =
      ExAws.CredentialsIni.File.parse_ini_file({:ok, example_credentials}, :system)
      |> ExAws.CredentialsIni.File.replace_token_key()

    assert credentials.sso_session == "somecompany"

    assert credentials.sso_start_url ==
             "https://start.us-gov-home.awsapps.com/directory/somecompany"

    assert credentials.sso_region == "us-gov-west-1"
    assert credentials.sso_account_id == "123456789101"
    assert credentials.sso_role_name == "SomeRole"
  end

  test "config file is parsed" do
    example_config = """
    [default]
    region = eu-west-1
    """

    config = ExAws.CredentialsIni.File.parse_ini_file({:ok, example_config}, "default")

    assert config.region == "eu-west-1"
  end

  test "rename_sso_credential_keys converts millisecond expiration to seconds" do
    # This matches the real AWS SSO GetRoleCredentials API response where expiration is an integer in milliseconds.
    # See: https://docs.aws.amazon.com/singlesignon/latest/PortalAPIReference/API_GetRoleCredentials.html
    payload = %{
      "roleCredentials" => %{
        "accessKeyId" => "ASIAIOSFODNN7EXAMPLE",
        "secretAccessKey" => "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        "sessionToken" => "IQoJb3JpZ2luX2VjEBs...",
        "expiration" => 1_770_246_973_949
      }
    }

    assert {:ok, credentials} = ExAws.CredentialsIni.File.rename_sso_credential_keys(payload)

    assert credentials.access_key_id == "ASIAIOSFODNN7EXAMPLE"
    assert credentials.secret_access_key == "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
    assert credentials.security_token == "IQoJb3JpZ2luX2VjEBs..."
    # 1770246973949 ms / 1000 = 1770246973 seconds
    assert credentials.expiration == 1_770_246_973
  end

  describe "split_command/2" do
    alias ExAws.CredentialsIni.File, as: CredentialsIni

    test "splits an unquoted credential_process on whitespace" do
      assert CredentialsIni.split_command("/usr/bin/helper --profile  dev", {:unix, :linux}) ==
               ["/usr/bin/helper", "--profile", "dev"]
    end

    test "keeps quoted paths and arguments together" do
      credential_process = ~s("/home/me/.aws/op cred helper.sh" "Vault" "AWS Access Key")

      assert CredentialsIni.split_command(credential_process, {:unix, :linux}) ==
               ["/home/me/.aws/op cred helper.sh", "Vault", "AWS Access Key"]

      assert CredentialsIni.split_command(~s(helper --name 'two words'), {:unix, :darwin}) ==
               ["helper", "--name", "two words"]
    end

    test "keeps backslashes in Windows paths" do
      credential_process = ~s("C:\\Program Files\\helper.exe" --profile "my profile" C:\\tmp\\x)

      assert CredentialsIni.split_command(credential_process, {:win32, :nt}) ==
               ["C:\\Program Files\\helper.exe", "--profile", "my profile", "C:\\tmp\\x"]
    end

    test "returns an empty list for a blank credential_process" do
      assert CredentialsIni.split_command("  ", {:unix, :linux}) == []
      assert CredentialsIni.split_command("  ", {:win32, :nt}) == []
    end
  end
end
