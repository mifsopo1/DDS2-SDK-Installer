<#
.SYNOPSIS
    Windowed front end for the DDS2 SDK installer.

.DESCRIPTION
    A WPF shell over Install-DDS2SDK.ps1. It does not reimplement any install logic:
    it launches the console script as a child process and parses its output, so there
    is exactly one source of truth for what setting up the SDK means.

    The console script's output is already structured, which is what makes this cheap:

        [N] Step name        step boundary
          + message          success
          ! message          warning
          X message          blocker
          - message          skipped
            message          info
              message        detail

    Styled to sit next to the DDS2 Mod Manager rather than look like a different tool.

    WPF is hosted in PowerShell rather than compiled, so the whole installer stays a
    folder of readable scripts with no build step and no unsigned binary for SmartScreen
    to complain about.
#>
[CmdletBinding()]
param(
    [string]$SdkRoot
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Windows.Forms

$GuiRoot       = Split-Path -Parent $MyInvocation.MyCommand.Path
$InstallerRoot = Split-Path -Parent $GuiRoot
$ConsoleScript = Join-Path $InstallerRoot 'Install-DDS2SDK.ps1'
$ConfigPath    = Join-Path $InstallerRoot 'install.config.json'
$StatePath     = Join-Path $InstallerRoot 'install.state.json'

# Taskbar identity, set BEFORE the first window exists.
#
# Windows binds a window's taskbar button to the process's AppUserModelID at creation.
# This used to run a thousand lines further down, after the XAML had already loaded, so
# it had no effect and the button kept PowerShell's icon no matter what Window.Icon said.
try {
    if (-not ('Dds2Sdk.Shell' -as [type])) {
        Add-Type -Namespace Dds2Sdk -Name Shell -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, PreserveSig = false)]
public static extern void SetCurrentProcessExplicitAppUserModelID(string AppID);

[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern System.IntPtr GetConsoleWindow();

[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
'@
    }
    [Dds2Sdk.Shell]::SetCurrentProcessExplicitAppUserModelID('Mif.DDS2.SdkInstaller')

    # Tuck the console away from here rather than with `powershell -WindowStyle Hidden`
    # in the launcher.
    #
    # That flag next to -ExecutionPolicy Bypass is the single most recognisable malware
    # launcher signature there is, and antivirus heuristics match the command line as a
    # string. Nexus quarantined v1.2.0 on upload. The window looks the same either way;
    # this just does not read like a dropper to a scanner.
    $console = [Dds2Sdk.Shell]::GetConsoleWindow()
    if ($console -ne [System.IntPtr]::Zero) { [Dds2Sdk.Shell]::ShowWindow($console, 0) | Out-Null }  # 0 = SW_HIDE
}
catch { }

# Load every module up front. Sdk.SelfUpdate calls Invoke-Git, which lives in Sdk.Common,
# and Sdk.Common was never imported here at all - so the self-update check and the commit
# stamp both died in their catch blocks with "The term 'Invoke-Git' is not recognized",
# reporting nothing. -Global because modules resolve commands from their own session state
# and then the global one.
foreach ($module in @('Sdk.Common', 'Sdk.Environment', 'Sdk.SelfUpdate', 'Sdk.Content')) {
    $modulePath = Join-Path $InstallerRoot "modules\$module.psm1"
    if (Test-Path -LiteralPath $modulePath) {
        try { Import-Module $modulePath -Force -Global -DisableNameChecking -ErrorAction Stop } catch { }
    }
}

if (-not (Test-Path -LiteralPath $ConsoleScript)) {
    [Windows.Forms.MessageBox]::Show("Install-DDS2SDK.ps1 was not found at:`n$ConsoleScript`n`nThe installer folder is incomplete - re-extract it from the SDK archive.",
        'DDS2 SDK Installer', 'OK', 'Error') | Out-Null
    exit 2
}

if (-not $SdkRoot) {
    # Not Split-Path -Parent: the installer sits at <SdkRoot>\modkit\installer, so the
    # parent is always "modkit". Walk up to the folder that actually holds the engine
    # or the project.
    try {
        Import-Module (Join-Path $InstallerRoot 'modules\Sdk.Environment.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $SdkRoot = Get-DefaultSdkRoot -StartPath $InstallerRoot
    }
    catch { $SdkRoot = Split-Path -Parent $InstallerRoot }
}

# ---------------------------------------------------------------------------------
# Bindable types
# ---------------------------------------------------------------------------------
# PSCustomObject does not raise change notifications, so live status updates need real
# INotifyPropertyChanged. C# 5 syntax only - PowerShell 5.1's Add-Type targets the
# .NET Framework compiler, so no expression-bodied members or string interpolation.
if (-not ('Dds2Sdk.StepItem' -as [type])) {
    Add-Type -ReferencedAssemblies PresentationCore, WindowsBase, System.Xaml -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Windows.Media;

namespace Dds2Sdk
{
    public class StepItem : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        private void Raise(string n)
        {
            if (PropertyChanged != null) PropertyChanged(this, new PropertyChangedEventArgs(n));
        }

        public int Number { get; set; }
        public string Name { get; set; }
        public string Label { get { return Number.ToString("00"); } }

        private string _status = "Waiting";
        public string Status
        {
            get { return _status; }
            set { _status = value; Raise("Status"); }
        }

        private string _detail = "";
        public string Detail
        {
            get { return _detail; }
            set { _detail = value; Raise("Detail"); }
        }

        private Brush _statusBrush = Brushes.Gray;
        public Brush StatusBrush
        {
            get { return _statusBrush; }
            set { _statusBrush = value; Raise("StatusBrush"); }
        }

        // Chip text needs its own brush. A single dark foreground is unreadable on the
        // muted "Waiting" chip and a single light one is unreadable on the bright ones.
        private Brush _statusTextBrush = Brushes.White;
        public Brush StatusTextBrush
        {
            get { return _statusTextBrush; }
            set { _statusTextBrush = value; Raise("StatusTextBrush"); }
        }

        private double _rowOpacity = 0.45;
        public double RowOpacity
        {
            get { return _rowOpacity; }
            set { _rowOpacity = value; Raise("RowOpacity"); }
        }
    }

    public class LogLine
    {
        public string Text { get; set; }
        public Brush Color { get; set; }
    }
}
'@
}

# ---------------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DDS2 SDK Installer" Height="880" Width="1200"
        MinHeight="560" MinWidth="900"
        WindowStartupLocation="CenterScreen"
        Background="#0D0D0F"
        TextOptions.TextFormattingMode="Display"
        FontFamily="Segoe UI">

  <Window.Resources>
    <SolidColorBrush x:Key="Panel"   Color="#16161A"/>
    <SolidColorBrush x:Key="Raised"  Color="#1E1E23"/>
    <SolidColorBrush x:Key="Line"    Color="#2A2A31"/>
    <SolidColorBrush x:Key="Text"    Color="#EAEAEE"/>
    <SolidColorBrush x:Key="Muted"   Color="#8B8B95"/>
    <SolidColorBrush x:Key="Accent"  Color="#7C5CFF"/>
    <SolidColorBrush x:Key="Good"    Color="#3FB950"/>

    <Style x:Key="Ghost" TargetType="Button">
      <Setter Property="Background" Value="{StaticResource Raised}"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="SnapsToDevicePixels" Value="True"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#26262C"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Background" Value="{StaticResource Accent}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Accent}"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="20,9"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="6">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#8E72FF"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Companion-app buttons. Colour-coded per app so they read as "launch something
         else" rather than another step of the install. -->
    <Style x:Key="Teal" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Foreground" Value="#3FBFB0"/>
      <Setter Property="BorderBrush" Value="#2A5F5A"/>
    </Style>
    <Style x:Key="Green" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Foreground" Value="#5FBF6A"/>
      <Setter Property="BorderBrush" Value="#2E5B33"/>
    </Style>
    <Style x:Key="Orange" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Foreground" Value="#E08A3C"/>
      <Setter Property="BorderBrush" Value="#6B4522"/>
    </Style>
    <Style x:Key="Blue" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Foreground" Value="#58A6FF"/>
      <Setter Property="BorderBrush" Value="#284A73"/>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Margin" Value="0,0,0,9"/>
    </Style>
  </Window.Resources>

  <Grid Margin="20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- ===== header ===== -->
    <Grid Grid.Row="0" Margin="0,0,0,18">
      <StackPanel>
        <StackPanel Orientation="Horizontal">
          <TextBlock Text="DDS2 SDK Installer" Foreground="{StaticResource Text}"
                     FontSize="25" FontWeight="SemiBold"/>
          <Border x:Name="VersionChip" CornerRadius="4" Padding="7,2" Margin="10,0,0,0"
                  VerticalAlignment="Center" Background="{StaticResource Raised}"
                  BorderBrush="{StaticResource Line}" BorderThickness="1">
            <TextBlock x:Name="VersionText" Foreground="{StaticResource Muted}"
                       FontSize="11.5" FontFamily="Consolas"/>
          </Border>
        </StackPanel>
        <TextBlock x:Name="SubTitle" Foreground="{StaticResource Muted}" FontSize="12.5" Margin="0,3,0,0"/>
      </StackPanel>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top">
        <Button x:Name="BtnGitHub" Content="Connect GitHub" Style="{StaticResource Blue}" Margin="0,0,8,0"
                ToolTip="How to link your GitHub account to Epic and join the Unreal Engine group - and set up automatic installer updates."/>
        <Button x:Name="BtnModManager" Content="Mod Manager" Style="{StaticResource Teal}" Margin="0,0,8,0"
                ToolTip="Opens Brando's DDS2 Mod Manager if it is installed, otherwise its Nexus page."/>
        <Button x:Name="BtnOpenEditor" Content="Unreal Editor" Style="{StaticResource Green}" Margin="0,0,8,0"
                ToolTip="Opens the DDS2 project in the cooked editor."/>
        <Button x:Name="BtnOpenBlender" Content="Blender" Style="{StaticResource Orange}" Margin="0,0,14,0"
                ToolTip="Opens Blender. MifBridge's addon connects it to the editor."/>
        <Button x:Name="BtnFolder" Content="Change folder..." Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
        <Button x:Name="BtnSettings" Content="Options" Style="{StaticResource Ghost}"/>
      </StackPanel>
    </Grid>

    <!-- ===== actions ===== -->
    <Grid Grid.Row="1" Margin="0,0,0,16">
      <StackPanel Orientation="Horizontal">
        <Button x:Name="BtnInstall" Content="Set up my SDK" Style="{StaticResource Primary}" Margin="0,0,10,0"/>
        <Button x:Name="BtnCheck"   Content="Preview changes" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
        <Button x:Name="BtnRepair"  Content="Fix a failed setup" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
        <Button x:Name="BtnUpdate"  Content="Update only" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
        <Button x:Name="BtnStop"    Content="Stop" Style="{StaticResource Ghost}" IsEnabled="False"/>
      </StackPanel>

      <Border HorizontalAlignment="Right" VerticalAlignment="Center" CornerRadius="6"
              Background="{StaticResource Raised}" BorderBrush="{StaticResource Line}"
              BorderThickness="1" Padding="12,7">
        <StackPanel Orientation="Horizontal">
          <Ellipse x:Name="StatusDot" Width="8" Height="8" Fill="{StaticResource Muted}"
                   VerticalAlignment="Center" Margin="0,0,8,0"/>
          <StackPanel>
            <TextBlock x:Name="StatusPill" Text="Ready" Foreground="{StaticResource Text}" FontSize="12.5"/>
            <TextBlock x:Name="StatusPillSub" Text="Nothing has been changed yet"
                       Foreground="{StaticResource Muted}" FontSize="11"/>
          </StackPanel>
        </StackPanel>
      </Border>
    </Grid>

    <!-- ===== steps + detail ===== -->
    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="14"/>
        <ColumnDefinition Width="330"/>
      </Grid.ColumnDefinitions>

      <Border Grid.Column="0" Background="{StaticResource Panel}" BorderBrush="{StaticResource Line}"
              BorderThickness="1" CornerRadius="8">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Border Grid.Row="0" BorderBrush="{StaticResource Line}" BorderThickness="0,0,0,1" Padding="16,11">
            <Grid>
              <TextBlock Text="Setup steps" Foreground="{StaticResource Text}" FontWeight="SemiBold" FontSize="13"/>
              <TextBlock x:Name="StepCount" HorizontalAlignment="Right" Foreground="{StaticResource Muted}" FontSize="12"/>
            </Grid>
          </Border>
          <ListBox x:Name="StepList" Grid.Row="1" Background="Transparent" BorderThickness="0"
                   ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                   ScrollViewer.VerticalScrollBarVisibility="Auto" Padding="6">
            <ListBox.ItemContainerStyle>
              <Style TargetType="ListBoxItem">
                <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
                <Setter Property="Padding" Value="0"/>
                <Setter Property="Background" Value="Transparent"/>
                <Setter Property="Template">
                  <Setter.Value>
                    <ControlTemplate TargetType="ListBoxItem">
                      <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="6" Margin="4,2">
                        <ContentPresenter/>
                      </Border>
                      <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                          <Setter TargetName="b" Property="Background" Value="#1E1E23"/>
                        </Trigger>
                        <Trigger Property="IsSelected" Value="True">
                          <Setter TargetName="b" Property="Background" Value="#232330"/>
                        </Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </Setter.Value>
                </Setter>
              </Style>
            </ListBox.ItemContainerStyle>
            <ListBox.ItemTemplate>
              <DataTemplate>
                <Grid Opacity="{Binding RowOpacity}" Margin="10,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="30"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Grid.Column="0" Text="{Binding Label}" Foreground="#6E6E78"
                             FontFamily="Consolas" FontSize="12" VerticalAlignment="Center"/>
                  <StackPanel Grid.Column="1" VerticalAlignment="Center">
                    <TextBlock Text="{Binding Name}" Foreground="#EAEAEE" FontSize="13.5"/>
                    <TextBlock Text="{Binding Detail}" Foreground="#7E7E88" FontSize="11.5"
                               TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
                  </StackPanel>
                  <Border Grid.Column="2" CornerRadius="4" Padding="10,3" VerticalAlignment="Center"
                          Background="{Binding StatusBrush}" MinWidth="76">
                    <TextBlock Text="{Binding Status}" Foreground="{Binding StatusTextBrush}"
                               FontSize="11" FontWeight="SemiBold" HorizontalAlignment="Center"/>
                  </Border>
                </Grid>
              </DataTemplate>
            </ListBox.ItemTemplate>
          </ListBox>
        </Grid>
      </Border>

      <Border Grid.Column="2" Background="{StaticResource Panel}" BorderBrush="{StaticResource Line}"
              BorderThickness="1" CornerRadius="8">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Border Grid.Row="0" BorderBrush="{StaticResource Line}" BorderThickness="0,0,0,1" Padding="16,11">
            <TextBlock Text="What happens" Foreground="{StaticResource Text}" FontWeight="SemiBold" FontSize="13"/>
          </Border>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="16,14">
            <Grid>
              <StackPanel x:Name="DetailPane">
                <TextBlock x:Name="DetailTitle" Foreground="{StaticResource Text}" FontSize="14"
                           FontWeight="SemiBold" TextWrapping="Wrap"/>
                <TextBlock x:Name="DetailBody" Foreground="{StaticResource Muted}" FontSize="12.5"
                           TextWrapping="Wrap" Margin="0,8,0,0" LineHeight="19"/>
              </StackPanel>
              <StackPanel x:Name="SummaryPane" Visibility="Collapsed">
                <TextBlock x:Name="SummaryTitle" Foreground="{StaticResource Text}" FontSize="15"
                           FontWeight="SemiBold" TextWrapping="Wrap"/>
                <TextBlock x:Name="SummaryBody" Foreground="{StaticResource Muted}" FontSize="12.5"
                           TextWrapping="Wrap" Margin="0,10,0,0" LineHeight="19"/>
              </StackPanel>
            </Grid>
          </ScrollViewer>
        </Grid>
      </Border>
    </Grid>

    <!-- ===== log header ===== -->
    <Grid Grid.Row="3" Margin="0,14,0,0">
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="StatusLine" Foreground="{StaticResource Muted}" FontSize="12.5"/>
        <Grid x:Name="BuildBarRow" Visibility="Collapsed" Margin="0,6,0,0" Width="420" HorizontalAlignment="Left">
          <ProgressBar x:Name="BuildBar" Height="6" Minimum="0" Maximum="100" Value="0"
                       Background="#1E1E23" Foreground="#7C5CFF" BorderThickness="0"/>
        </Grid>
        <TextBlock x:Name="BuildBarText" Foreground="#7C5CFF" FontSize="11" Margin="0,4,0,0"/>
      </StackPanel>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="BtnSaveLog" Content="Save log" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
        <Button x:Name="BtnToggleLog" Content="Hide log" Style="{StaticResource Ghost}"/>
      </StackPanel>
    </Grid>

    <!-- ===== log ===== -->
    <Border x:Name="LogPanel" Grid.Row="4" Height="170" Margin="0,10,0,0" CornerRadius="8"
            Background="#0A0A0C" BorderBrush="{StaticResource Line}" BorderThickness="1">
      <ListBox x:Name="LogList" Background="Transparent" BorderThickness="0" Padding="10,8"
               ScrollViewer.HorizontalScrollBarVisibility="Auto"
               VirtualizingStackPanel.IsVirtualizing="True">
        <ListBox.ItemContainerStyle>
          <Style TargetType="ListBoxItem">
            <Setter Property="Padding" Value="0"/>
            <Setter Property="Margin" Value="0"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="ListBoxItem"><ContentPresenter/></ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </ListBox.ItemContainerStyle>
        <ListBox.ItemTemplate>
          <DataTemplate>
            <TextBlock Text="{Binding Text}" Foreground="{Binding Color}"
                       FontFamily="Consolas" FontSize="12" TextWrapping="NoWrap"/>
          </DataTemplate>
        </ListBox.ItemTemplate>
      </ListBox>
    </Border>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$window = [Windows.Markup.XamlReader]::Load($reader)

function Find-Control { param([string]$Name) return $window.FindName($Name) }

$ui = @{}
foreach ($name in @('SubTitle','BtnFolder','BtnSettings','BtnInstall','BtnCheck','BtnRepair','BtnUpdate','BtnStop',
                    'StatusDot','StatusPill','StatusPillSub','StepList','StepCount','DetailTitle','DetailBody',
                    'StatusLine','BtnSaveLog','BtnToggleLog','LogPanel','LogList',
                    'BuildBar','BuildBarRow','BuildBarText','DetailPane','SummaryPane','SummaryBody','SummaryTitle',
                    'BtnModManager','BtnOpenEditor','BtnOpenBlender','BtnGitHub','VersionChip','VersionText')) {
    $ui[$name] = Find-Control $name
}

# A name in the XAML that is missing from the list above resolves to $null, and the only
# symptom is "You cannot call a method on a null-valued expression" from whichever
# Add_Click touches it first - hundreds of lines away from the actual mistake. Check the
# whole set up front and name the offender.
$missing = @($ui.Keys | Where-Object { -not $ui[$_] })
if ($missing.Count -gt 0) {
    [Windows.Forms.MessageBox]::Show(
        "These controls were not found in the layout:`n`n    $($missing -join "`n    ")`n`nThe XAML and the control list are out of sync.",
        'DDS2 SDK Installer', 'OK', 'Error') | Out-Null
    exit 2
}

# ---------------------------------------------------------------------------------
# Palette + step catalogue
# ---------------------------------------------------------------------------------
function New-Brush { param([string]$Hex) return (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($Hex))) }

# Chip background paired with a text colour that actually reads on it.
$Chip = @{
    Waiting = @{ Bg = New-Brush '#2A2A33'; Fg = New-Brush '#8B8B95' }
    Running = @{ Bg = New-Brush '#58A6FF'; Fg = New-Brush '#06121F' }
    Done    = @{ Bg = New-Brush '#3FB950'; Fg = New-Brush '#08160D' }
    Warn    = @{ Bg = New-Brush '#E3B341'; Fg = New-Brush '#1A1405' }
    Stop    = @{ Bg = New-Brush '#F85149'; Fg = New-Brush '#1F0705' }
    Skip    = @{ Bg = New-Brush '#33333C'; Fg = New-Brush '#7E7E88' }
}
$LogBrush = @{
    ok     = New-Brush '#3FB950'
    warn   = New-Brush '#E3B341'
    stop   = New-Brush '#F85149'
    step   = New-Brush '#9E86FF'
    info   = New-Brush '#C9C9D2'
    detail = New-Brush '#70707B'
    skip   = New-Brush '#5E5E68'
}

# Plain-language names. The console script's own step titles are written for a log;
# these are written for someone deciding whether to click the button.
$StepCatalogue = @(
    @{ N = 1;  Name = 'Check this PC';                Body = "Reads your CPU, memory and free disk, and works out how many compiler jobs this machine can actually sustain.`n`nMore cores does not mean more jobs - each job needs about 1.5 GB, so memory usually sets the limit." }
    @{ N = 2;  Name = 'Find the SDK';                 Body = "Locates the engine and the game project, whether you extracted them together or separately.`n`nIf either turns up outside the folder you pointed at, you get asked before anything is touched." }
    @{ N = 3;  Name = 'Check build tools';            Body = "Looks for Visual Studio 2022 with the C++ tools and a Windows SDK.`n`nMissing them is not fatal - everything else still gets set up, the build is skipped, and you are told exactly which components to install." }
    @{ N = 4;  Name = 'Find your game';               Body = "Finds your copy of Drug Dealer Simulator 2 - Steam, Epic and GOG are all checked automatically.`n`nIf you have it somewhere unusual, point at it once and it is remembered." }
    @{ N = 5;  Name = 'Look for a broken setup';      Body = "Finds what an earlier attempt left behind: dead engine registrations, a half-finished build, a stale solution, a plugin unzipped by hand.`n`nThis only ever looks. Nothing is deleted unless you choose 'Fix a failed setup', and even then each item is confirmed." }
    @{ N = 6;  Name = 'Check for updates';            Body = "Tells you whether a newer engine or SDK has been published. It never updates the engine behind your back." }
    @{ N = 7;  Name = 'Get the modding plugins';      Body = "Installs or updates MifBridge and MifKismetReconstructor.`n`nIf you have edited either of them, they are left completely alone." }
    @{ N = 8;  Name = 'Connect project to engine';    Body = "Points the project at this engine and at your installed game, so the game's content loads when the editor opens.`n`nThis is the step that fixes the plugin error you get from opening the project against the wrong engine." }
    @{ N = 9;  Name = 'Turn on the modkit features';  Body = "Applies the modkit settings and the water locator.`n`nWithout this the modkit console commands exist but do nothing, which is the usual reason people think the SDK is broken." }
    @{ N = 10; Name = 'Get the asset list';           Body = "Pulls the asset registry out of your own copy of the game.`n`nThis is what makes the game's assets show up in the Content Browser. Skip it and the editor opens to an empty asset list." }
    @{ N = 11; Name = 'Optional tools';               Body = "Finds FModel and retoc if you have them, and can download them for you.`n`nNeither is needed to start modding." }
    @{ N = 12; Name = 'Extract assets (optional)';    Body = "Off by default, and not needed - the editor reads the game's content directly.`n`nThis only makes loose copies for reference, and deliberately keeps them out of the project folder." }
    @{ N = 13; Name = 'Create the Visual Studio solution'; Body = "Generates the .sln next to the project, using the right settings for the kind of engine build you have." }
    @{ N = 14; Name = 'Build the editor';             Body = "The long one, and the only step you will really wait on.`n`nA full build is about 2973 compile and link steps. On a fast desktop (20 parallel compiles) that measured 40 minutes. On a 4-core laptop it can be several hours - the installer tells you its estimate before it starts.`n`nYou can keep using the PC. Progress is shown as it goes, and it is safe to leave alone. Later builds only redo what changed, so they are far quicker." }
    @{ N = 15; Name = 'Create the shortcut';          Body = "Makes a desktop shortcut and a launcher that open the project against the correct engine every time." }
)

$Steps = New-Object System.Collections.ObjectModel.ObservableCollection[Dds2Sdk.StepItem]
function Reset-Steps {
    $Steps.Clear()
    foreach ($entry in $StepCatalogue) {
        $item = New-Object Dds2Sdk.StepItem
        $item.Number = $entry.N
        $item.Name = $entry.Name
        $item.Status = 'Waiting'
        $item.StatusBrush = $Chip.Waiting.Bg
        $item.StatusTextBrush = $Chip.Waiting.Fg
        $item.RowOpacity = 0.45
        $Steps.Add($item)
    }
}
Reset-Steps
$ui.StepList.ItemsSource = $Steps
$ui.StepCount.Text = "$($Steps.Count) steps"

$LogLines = New-Object System.Collections.ObjectModel.ObservableCollection[Dds2Sdk.LogLine]
$ui.LogList.ItemsSource = $LogLines

# ---------------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------------
$script:Proc = $null
$script:Queue = New-Object System.Collections.Concurrent.ConcurrentQueue[string]
$script:CurrentStep = 0
$script:SawWarning = $false
$script:SawBlocker = $false
$script:SdkRoot = $SdkRoot

$script:Options = @{
    Repair            = $false
    PullAssets        = $false
    ConfigureFModel   = $false
    FetchTools        = $false
    SkipBuild         = $false
    SkipPlugins       = $false
    ForceAssetRegistry= $false
    PaksDirectory     = ''
    Jobs              = 0
}

# Pre-fill the game folder from whatever a previous run remembered.
if (Test-Path -LiteralPath $StatePath) {
    try {
        $saved = (Get-Content -LiteralPath $StatePath -Raw) | ConvertFrom-Json
        if ($saved.PSObject.Properties.Name -contains 'PaksDirectory') { $script:Options.PaksDirectory = $saved.PaksDirectory }
    }
    catch { }
}

function Resolve-Layout {
    <#
      Works out where the engine and project actually are, and remembers them so they can
      be passed explicitly on every run.

      This is not optional. The window always runs the console script with -Unattended so
      the child never blocks on a prompt, and -Unattended deliberately refuses to adopt an
      engine found outside the SDK root - silently using whatever engine happens to sit
      next to the folder you pointed at is exactly the mistake that binds a project to a
      stock engine and produces the DLSS plugin error.

      Resolving here and passing -EngineRoot / -ProjectRoot removes the ambiguity instead
      of suppressing the check.
    #>
    $script:ResolvedEngine = $null
    $script:ResolvedProject = $null
    $script:EngineOutsideRoot = $false
    try {
        Import-Module (Join-Path $InstallerRoot 'modules\Sdk.Environment.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $layout = Resolve-SdkLayout -StartPath $script:SdkRoot -ProjectName 'DrugDealerSimulator2'
        if ($layout.EngineRoot)  { $script:ResolvedEngine = $layout.EngineRoot }
        if ($layout.ProjectRoot) { $script:ResolvedProject = $layout.ProjectRoot }
        $script:EngineOutsideRoot = [bool]$layout.EngineOutsideRoot
        return $layout
    }
    catch { return $null }
}

function Set-SubTitle {
    $layout = Resolve-Layout
    $ui.SubTitle.Text = "SDK folder: $script:SdkRoot"

    if (-not $layout -or -not $layout.EngineRoot) {
        $ui.SubTitle.Text += '   -   no engine found here'
        Set-Pill 'Engine not found' 'Use "Change folder..." to point at the SDK' '#E3B341'
        return
    }

    $bits = @()
    if ($layout.EngineOutsideRoot)  { $bits += "engine: $($layout.EngineRoot)" }
    if ($layout.ProjectOutsideRoot) { $bits += "project: $($layout.ProjectRoot)" }
    if ($bits.Count -gt 0) {
        # Normal for a split extraction - say so rather than failing later.
        $ui.SubTitle.Text += "   -   " + ($bits -join '   ')
        Add-Log "Engine and project are in separate folders - both will be used explicitly." 'info'
        foreach ($b in $bits) { Add-Log "  $b" 'detail' }
    }
}
# Deliberately NOT called here. Set-SubTitle uses Add-Log and Set-Pill, which are defined
# further down, and PowerShell resolves functions at call time - invoking it at this point
# dies with "The term 'Add-Log' is not recognized". It runs in the opening-state block at
# the bottom instead, once everything it needs exists.

function Set-Pill {
    param([string]$Text, [string]$Sub, [string]$Hex)
    $ui.StatusPill.Text = $Text
    $ui.StatusPillSub.Text = $Sub
    $ui.StatusDot.Fill = New-Brush $Hex
}

function Add-Log {
    param([string]$Text, [string]$Kind = 'info')
    $line = New-Object Dds2Sdk.LogLine
    $line.Text = $Text
    $line.Color = $LogBrush[$Kind]
    $LogLines.Add($line)
    while ($LogLines.Count -gt 3000) { $LogLines.RemoveAt(0) }
    $ui.LogList.ScrollIntoView($line)
}

function Set-StepState {
    param([int]$Number, [string]$Status, [string]$Kind, [string]$Detail)
    $step = $Steps | Where-Object { $_.Number -eq $Number } | Select-Object -First 1
    if (-not $step) { return }
    $step.Status = $Status
    $step.StatusBrush = $Chip[$Kind].Bg
    $step.StatusTextBrush = $Chip[$Kind].Fg
    $step.RowOpacity = 1.0
    if ($PSBoundParameters.ContainsKey('Detail')) { $step.Detail = $Detail }
}

# ---------------------------------------------------------------------------------
# Output parsing
# ---------------------------------------------------------------------------------
function Read-InstallerLine {
    <#
      Maps a console line onto the step list. The console script's glyph vocabulary is
      the contract here - see the header comment.
    #>
    param([string]$Raw)

    if ($null -eq $Raw) { return }
    $line = $Raw.TrimEnd()
    if ($line -match '^\s*$') { return }
    if ($line -match '^=+$') { return }

    # [N] Step title
    $m = [regex]::Match($line, '^\[(\d+)\]\s+(.*)$')
    if ($m.Success) {
        $number = [int]$m.Groups[1].Value
        # Close out the previous step if it never reported anything conclusive.
        if ($script:CurrentStep -gt 0) {
            $previous = $Steps | Where-Object { $_.Number -eq $script:CurrentStep } | Select-Object -First 1
            if ($previous -and $previous.Status -eq 'Running') {
                Set-StepState -Number $script:CurrentStep -Status 'Done' -Kind 'Done'
            }
        }
        $script:CurrentStep = $number
        Set-StepState -Number $number -Status 'Running' -Kind 'Running' -Detail ''
        $target = $Steps | Where-Object { $_.Number -eq $number } | Select-Object -First 1
        if ($target) { $ui.StepList.ScrollIntoView($target) }
        Add-Log $line 'step'
        $ui.StatusLine.Text = $m.Groups[2].Value
        return
    }

    $trimmed = $line.TrimStart()

    # "% 42 | Downloading part 2 of 5 ..." from Write-Progressive. The build gets a bar
    # for free from UnrealBuildTool's own output; an 8 GB download has to report itself,
    # or the step sits on "Running" for fifteen minutes looking exactly like a hang.
    $prog = [regex]::Match($trimmed, '^%\s+(-?\d+)\s*\|\s*(.*)$')
    if ($prog.Success) {
        $pct = [int]$prog.Groups[1].Value
        $what = $prog.Groups[2].Value
        $ui.BuildBarRow.Visibility = 'Visible'
        if ($pct -lt 0) {
            # Nothing measurable - a moving bar, not a made-up number.
            $ui.BuildBar.IsIndeterminate = $true
            $ui.BuildBarText.Text = $what
            Set-StepState -Number $script:CurrentStep -Status '...' -Kind 'Running' -Detail $what
        }
        else {
            $ui.BuildBar.IsIndeterminate = $false
            $ui.BuildBar.Maximum = 100
            $ui.BuildBar.Value = $pct
            $ui.BuildBarText.Text = "$pct%  -  $what"
            Set-StepState -Number $script:CurrentStep -Status "$pct%" -Kind 'Running' -Detail $what
        }
        $ui.StatusLine.Text = $what
        # Every percent would be a hundred near-identical log lines; the bar carries it.
        if ($pct -lt 0 -or $pct -eq 100 -or ($pct % 10) -eq 0) { Add-Log "  $what" 'detail' }
        return
    }

    # UnrealBuildTool emits "[12/486] Compile Module.Foo.cpp" for every action. Without
    # this the build step sits on "Running" for up to 90 minutes with no sign of life,
    # which is indistinguishable from a hang.
    $progress = [regex]::Match($trimmed, '^\[(\d+)/(\d+)\]\s*(.*)$')
    if ($progress.Success) {
        $done = [int]$progress.Groups[1].Value
        $total = [int]$progress.Groups[2].Value
        if ($total -gt 0) {
            $percent = [Math]::Round(($done / $total) * 100)
            $ui.BuildBarRow.Visibility = 'Visible'
            $ui.BuildBar.Maximum = $total
            $ui.BuildBar.Value = $done
            $ui.BuildBarText.Text = "$percent%  -  $done of $total"
            Set-StepState -Number $script:CurrentStep -Status "$percent%" -Kind 'Running' `
                          -Detail $progress.Groups[3].Value
            $ui.StatusLine.Text = "Building - $done of $total ($percent%)"
        }
        # One log line per compile would be thousands of entries; the bar carries it.
        if ($done -eq 1 -or $done -eq $total -or ($done % 25) -eq 0) { Add-Log $line 'detail' }
        return
    }

    if ($trimmed.StartsWith('+ ')) {
        Add-Log $line 'ok'
        Set-StepState -Number $script:CurrentStep -Status 'Done' -Kind 'Done' -Detail $trimmed.Substring(2)
        return
    }
    if ($trimmed.StartsWith('! ')) {
        $script:SawWarning = $true
        Add-Log $line 'warn'
        Set-StepState -Number $script:CurrentStep -Status 'Attention' -Kind 'Warn' -Detail $trimmed.Substring(2)
        return
    }
    if ($trimmed.StartsWith('X ')) {
        $script:SawBlocker = $true
        Add-Log $line 'stop'
        Set-StepState -Number $script:CurrentStep -Status 'Blocked' -Kind 'Stop' -Detail $trimmed.Substring(2)
        return
    }
    # Indent matters here. Write-Skip emits "  - message" at two spaces; a detail line is
    # indented six or more. A finding that lists paths as "      - C:\path" was therefore
    # read as a skip, which is how step 5 ended up chipped "Skipped" with the detail ".vs"
    # while the scan had actually found things. Only a shallow "- " is a real skip.
    $indent = $line.Length - $trimmed.Length
    if ($trimmed.StartsWith('- ') -and $indent -le 3) {
        Add-Log $line 'skip'
        Set-StepState -Number $script:CurrentStep -Status 'Skipped' -Kind 'Skip' -Detail $trimmed.Substring(2)
        return
    }
    if ($trimmed.StartsWith('> ')) { Add-Log $line 'detail'; return }

    # Indent depth separates info from detail in the console script.
    $indent = $line.Length - $trimmed.Length
    if ($indent -ge 6) { Add-Log $line 'detail' } else { Add-Log $line 'info' }
}

# ---------------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------------
function Get-QuotedArg {
    <#
    .SYNOPSIS
        Quote a value for a Windows child-process command line, safely.
    .DESCRIPTION
        Windows parses a backslash immediately before the closing quote as an ESCAPE, so "D:\"
        reaches the child as  D:"  - which is not a legal path. That is why "Update only" failed
        at step 0 with "Illegal characters in path" whenever the SDK folder was a drive root.

        Doubling the trailing run of backslashes is the documented fix, and it is a no-op for
        every path that does not end in one.
    #>
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    $trailing = [regex]::Match($Value, '\\*$').Value
    return '"' + $Value + $trailing + '"'
}

function Build-Arguments {
    param([string]$Mode)

    $list = New-Object System.Collections.ArrayList
    [void]$list.Add('-NoProfile')
    [void]$list.Add('-ExecutionPolicy'); [void]$list.Add('Bypass')
    [void]$list.Add('-File'); [void]$list.Add((Get-QuotedArg $ConsoleScript))
    [void]$list.Add('-SdkRoot'); [void]$list.Add((Get-QuotedArg $script:SdkRoot))

    # Pass the resolved halves explicitly. Without these, a split extraction (engine in
    # one folder, project in another) hits the outside-the-root guard, which refuses under
    # -Unattended and reports "Ambiguous SDK layout".
    if ($script:ResolvedEngine)  { [void]$list.Add('-EngineRoot');  [void]$list.Add((Get-QuotedArg $script:ResolvedEngine)) }
    if ($script:ResolvedProject) { [void]$list.Add('-ProjectRoot'); [void]$list.Add((Get-QuotedArg $script:ResolvedProject)) }

    # The window collects every decision up front, so the child never needs to prompt.
    [void]$list.Add('-Unattended')

    switch ($Mode) {
        'Check'  { [void]$list.Add('-CheckOnly') }
        'Update' { [void]$list.Add('-UpdateOnly') }
        'Repair' { [void]$list.Add('-Repair') }
        # Fetch the missing halves and stop. Building against an engine that finished
        # downloading two seconds ago is a separate decision, so it is a separate press.
        'Download' {
            [void]$list.Add('-PullSdk')
            [void]$list.Add('-SkipBuild')
            [void]$list.Add('-SkipPlugins')
        }
    }

    if ($Mode -eq 'Install' -or $Mode -eq 'Repair') {
        if ($script:Options.Repair -and $Mode -ne 'Repair') { [void]$list.Add('-Repair') }
        if ($script:Options.SkipBuild)          { [void]$list.Add('-SkipBuild') }
        if ($script:Options.SkipPlugins)        { [void]$list.Add('-SkipPlugins') }
        if ($script:Options.PullAssets)         { [void]$list.Add('-PullAssets') }
        if ($script:Options.ConfigureFModel)    { [void]$list.Add('-ConfigureFModel') }
        if ($script:Options.FetchTools)         { [void]$list.Add('-FetchTools') }
        if ($script:Options.ForceAssetRegistry) { [void]$list.Add('-ForceAssetRegistry') }
        if ($script:Options.Jobs -gt 0)         { [void]$list.Add('-Jobs'); [void]$list.Add($script:Options.Jobs) }
    }

    if ($script:Options.PaksDirectory) {
        [void]$list.Add('-PaksDirectory'); [void]$list.Add("`"$($script:Options.PaksDirectory)`"")
    }

    return ($list -join ' ')
}

function Set-Busy {
    param([bool]$Busy)
    foreach ($name in @('BtnInstall','BtnCheck','BtnRepair','BtnUpdate','BtnSettings','BtnFolder')) {
        $ui[$name].IsEnabled = -not $Busy
    }
    $ui.BtnStop.IsEnabled = $Busy
}

function Test-BlockingProcesses {
    <#
      Pre-flight, not post-mortem.

      The console script reports a running editor and carries on, which is right for a
      log you read afterwards. In a window it is wrong: the user clicks the button,
      watches fifteen steps scroll past, and only then learns the build could never have
      linked because the editor had its own DLLs open. Catch it before anything starts.

      Returns $true when it is safe to proceed.
    #>
    param([string]$Mode)

    # Only the build actually contends for locked files.
    if ($Mode -ne 'Install') { return $true }
    if ($script:Options.SkipBuild) { return $true }

    while ($true) {
        $running = @(Get-Process -Name 'UnrealEditor', 'UnrealEditor-Cmd', 'UnrealBuildTool', 'MSBuild' -ErrorAction SilentlyContinue)
        if ($running.Count -eq 0) { return $true }

        $names = ($running | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
        $answer = [Windows.Forms.MessageBox]::Show(
            "These are still running and will make the build fail:`n`n    $names`n`nA running editor keeps its own files open, so the build cannot replace them. Close it, then press Retry.`n`nRetry  - check again`nIgnore - set everything up but skip the build`nCancel - do nothing",
            'Close the editor first', 'AbortRetryIgnore', 'Warning')

        switch ($answer) {
            'Retry'  { continue }
            'Ignore' {
                $script:Options.SkipBuild = $true
                Add-Log 'Editor still running - everything will be set up, but the build is skipped.' 'warn'
                return $true
            }
            default  { return $false }
        }
    }
}

function Get-BuildEstimate {
    <#
      Rough wall-clock estimate for the build, scaled to this machine.

      Anchored on a measured run rather than a guess: a full rebuild of the DDS2 editor
      is ~2973 compile/link actions, and it took 40 minutes at 20 parallel actions. That
      is ~800 job-minutes of work, so the estimate is 800 / jobs, widened generously
      because disk speed and whether the engine also needs rebuilding both move it a lot.

      The number matters because the alternative is a progress bar that looks stuck. A
      four-core laptop is looking at hours, not the "20-90 minutes" a fast desktop sees,
      and telling someone that up front is the difference between waiting and force-
      quitting halfway through a link step.
    #>
    try {
        Import-Module (Join-Path $InstallerRoot 'modules\Sdk.Environment.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $capacity = Get-BuildCapacity -GbPerCompileAction 1.5
    }
    catch { return $null }

    $jobs = $capacity.RecommendedJobs
    if ($script:Options.Jobs -gt 0) { $jobs = $script:Options.Jobs }
    if ($jobs -lt 1) { $jobs = 1 }

    $centre = 800.0 / $jobs
    $low  = [Math]::Max(15, [Math]::Round($centre * 0.75))
    $high = [Math]::Round($centre * 1.8)

    return [pscustomobject]@{
        Jobs      = $jobs
        LimitedBy = $capacity.LimitedBy
        RamGB     = $capacity.RamGB
        LowMin    = $low
        HighMin   = $high
        Text      = $(if ($high -ge 90) {
                        "roughly {0} minutes to {1} hours" -f $low, [Math]::Round($high / 60.0, 1)
                     } else {
                        "roughly {0} to {1} minutes" -f $low, $high
                     })
    }
}

function Confirm-BuildTime {
    <#
      Says how long this will take before it starts, not after.
    #>
    param([string]$Mode)

    if ($Mode -ne 'Install') { return $true }
    if ($script:Options.SkipBuild) { return $true }

    $estimate = Get-BuildEstimate
    if (-not $estimate) { return $true }

    $limit = ''
    if ($estimate.LimitedBy -eq 'RAM') {
        $limit = "`n`nThis machine has $($estimate.RamGB) GB of RAM, which caps it at $($estimate.Jobs) parallel compiles. More would page to disk and finish slower, not faster."
    }

    $answer = [Windows.Forms.MessageBox]::Show(
        ("Compiling the editor is the long part of setup.`n`n" +
         "On this PC, expect $($estimate.Text) - it uses $($estimate.Jobs) parallel compiles." +
         "$limit`n`n" +
         "You can keep using the PC, though it will be busy. Progress is shown as it goes, and the window can be left alone.`n`n" +
         "Start now?"),
        'This will take a while', 'OKCancel', 'Information')

    if ($answer -ne 'OK') {
        Add-Log 'Cancelled before the build started.' 'info'
        return $false
    }

    Add-Log "Build will use $($estimate.Jobs) parallel compiles - expect $($estimate.Text)." 'info'
    return $true
}

function Start-Install {
    param([string]$Mode)

    if ($script:Proc -and -not $script:Proc.HasExited) { return }
    if (-not (Test-BlockingProcesses -Mode $Mode)) { return }
    if (-not (Confirm-BuildTime -Mode $Mode)) { return }

    Reset-Steps
    $LogLines.Clear()
    $script:CurrentStep = 0
    $script:SawWarning = $false
    $script:SawBlocker = $false

    $script:Mode = $Mode


    # -Repair with -Unattended declines every destructive action by design, so the
    # window has to say that rather than let someone click it and see nothing happen.
    if ($Mode -eq 'Repair') {
        $answer = [Windows.Forms.MessageBox]::Show(
            "This removes what a failed setup left behind: dead engine registrations, build files from a build that never finished, and stale Visual Studio files.`n`nYour Content folder, saved games, backups and any plugin you have edited are never touched.`n`nGo ahead?",
            'Fix a failed setup', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
    }

    $arguments = Build-Arguments -Mode $Mode
    Add-Log "Running: powershell $arguments" 'detail'

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $psi.Arguments = $arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $script:Proc = New-Object System.Diagnostics.Process
    $script:Proc.StartInfo = $psi
    $script:Proc.EnableRaisingEvents = $true

    # Handlers run on a worker thread, so they may only touch the queue - the timer
    # moves lines onto the UI thread.
    $queue = $script:Queue
    $onOutput = {
        param($sender, $e)
        if ($null -ne $e.Data) { $queue.Enqueue($e.Data) }
    }.GetNewClosure()

    Register-ObjectEvent -InputObject $script:Proc -EventName OutputDataReceived -Action $onOutput | Out-Null
    Register-ObjectEvent -InputObject $script:Proc -EventName ErrorDataReceived  -Action $onOutput | Out-Null

    [void]$script:Proc.Start()
    $script:Proc.BeginOutputReadLine()
    $script:Proc.BeginErrorReadLine()

    Set-Busy $true
    switch ($Mode) {
        'Check'  { Set-Pill 'Previewing' 'Nothing will be changed' '#58A6FF' }
        'Update' { Set-Pill 'Updating' 'Fetching the latest' '#58A6FF' }
        'Repair' { Set-Pill 'Cleaning up' 'Removing a failed setup' '#58A6FF' }
        default  { Set-Pill 'Setting up' 'This can take a while' '#58A6FF' }
    }
}

function Stop-Install {
    if ($script:Proc -and -not $script:Proc.HasExited) {
        try { $script:Proc.Kill() } catch { }
        Add-Log 'Stopped.' 'warn'
    }
}

function Show-Summary {
    <#
      Replaces the explainer panel once a run ends. The console prints a results table
      that the window would otherwise discard, and "it went green" is not the same as
      knowing what actually happened.
    #>
    param([int]$Code, [string]$Mode)

    $done      = @($Steps | Where-Object { $_.Status -eq 'Done' -or $_.Status -match '^\d+%$' }).Count
    $attention = @($Steps | Where-Object { $_.Status -eq 'Attention' })
    $blocked   = @($Steps | Where-Object { $_.Status -eq 'Blocked' })
    $skipped   = @($Steps | Where-Object { $_.Status -eq 'Skipped' })
    $waiting   = @($Steps | Where-Object { $_.Status -eq 'Waiting' })

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("$done of $($Steps.Count) steps completed.")

    if ($skipped.Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add("Skipped ($($skipped.Count)):")
        foreach ($s in $skipped) { [void]$lines.Add("   - $($s.Name)") }
    }
    if ($attention.Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add("Needs a look ($($attention.Count)):")
        foreach ($s in $attention) { [void]$lines.Add("   ! $($s.Name)`n     $($s.Detail)") }
    }
    if ($blocked.Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add("Stopped ($($blocked.Count)):")
        foreach ($s in $blocked) { [void]$lines.Add("   X $($s.Name)`n     $($s.Detail)") }
    }
    if ($waiting.Count -gt 0 -and $Code -ne 0) {
        [void]$lines.Add('')
        [void]$lines.Add("Never ran ($($waiting.Count)) - the run ended early.")
    }

    [void]$lines.Add('')
    if ($Code -eq 0 -and $blocked.Count -eq 0) {
        if ($Mode -eq 'Check') {
            $ui.SummaryTitle.Text = 'Preview finished'
            [void]$lines.Add('Nothing was changed. Press "Set up my SDK" to apply this for real.')
        }
        elseif ($Mode -eq 'Download') {
            $ui.SummaryTitle.Text = 'Download finished'
            [void]$lines.Add('The SDK is in place. Press "Set up my SDK" to wire it up and build the editor.')
            [void]$lines.Add('')
            [void]$lines.Add('If the engine was reported as not published yet, download it from where you')
            [void]$lines.Add('got the SDK and extract it here - then press "Set up my SDK".')
        }
        else {
            $ui.SummaryTitle.Text = 'Setup finished'
            [void]$lines.Add('What to expect next:')
            [void]$lines.Add('   - Open the project from the desktop shortcut.')
            [void]$lines.Add('   - The first launch is slow while shaders compile. It is not frozen.')
            [void]$lines.Add('   - Use Unlit view mode. Lit renders black, because Lumen has no cooked data.')
        }
    }
    else {
        $ui.SummaryTitle.Text = 'Setup did not finish'
        [void]$lines.Add('Nothing is half-applied: each step either completed or was skipped, and every')
        [void]$lines.Add('file that was touched has a .bak next to it. Fix what is listed above and run again.')
    }

    $ui.SummaryBody.Text = ($lines -join "`n")
    $ui.DetailPane.Visibility = 'Collapsed'
    $ui.SummaryPane.Visibility = 'Visible'
}

function Complete-Install {
    $code = 1
    try { $code = $script:Proc.ExitCode } catch { }

    if ($script:CurrentStep -gt 0) {
        $last = $Steps | Where-Object { $_.Number -eq $script:CurrentStep } | Select-Object -First 1
        if ($last -and ($last.Status -eq 'Running' -or $last.Status -match '^\d+%$')) {
            Set-StepState -Number $script:CurrentStep -Status 'Done' -Kind 'Done'
        }
    }

    $ui.BuildBarRow.Visibility = 'Collapsed'
    $ui.BuildBarText.Text = ''
    # An indeterminate bar left set would animate forever behind the next run.
    $ui.BuildBar.IsIndeterminate = $false
    $ui.BuildBar.Value = 0

    if ($code -eq 0 -and -not $script:SawBlocker) {
        if ($script:SawWarning) {
            Set-Pill 'Finished with notes' 'Worth a look at the yellow lines' '#E3B341'
            $ui.StatusLine.Text = 'Finished. Some things need your attention - see the summary.'
        }
        else {
            Set-Pill 'Ready to mod' 'Open the project from your desktop shortcut' '#3FB950'
            $ui.StatusLine.Text = 'Done. First launch is slow while shaders compile - that is normal.'
        }
    }
    else {
        Set-Pill 'Did not finish' 'See the summary and the red log lines' '#F85149'
        $ui.StatusLine.Text = 'Something stopped the setup. The summary has the detail.'
    }

    Show-Summary -Code $code -Mode $script:Mode

    Set-Busy $false
    $script:Proc = $null
    Get-EventSubscriber | Where-Object { $_.SourceObject -is [System.Diagnostics.Process] } | Unregister-Event -ErrorAction SilentlyContinue
}

# Drains the worker queue onto the UI thread.
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(60)
$timer.Add_Tick({
    $line = $null
    $budget = 200   # keep the UI responsive when a build floods the pipe
    while ($budget -gt 0 -and $script:Queue.TryDequeue([ref]$line)) {
        Read-InstallerLine $line
        $budget--
    }
    if ($script:Proc -and $script:Proc.HasExited -and $script:Queue.IsEmpty) {
        # HasExited going true does NOT mean the output is all here. The async readers
        # started by BeginOutputReadLine deliver on worker threads and can still have
        # buffered lines when the process object reports exit, so "exited and the queue
        # happens to be empty right now" fires early - the summary was computed before
        # the last steps were parsed, which is why it read "0 of 15 steps completed"
        # while the list plainly showed several done, and why the final step stayed
        # stuck on Running.
        #
        # The parameterless WaitForExit() is the documented way to wait for the async
        # readers to finish too; the overload taking a timeout does not do that. The
        # process has already exited, so this returns immediately.
        try { $script:Proc.WaitForExit() } catch { }

        # Anything the flush released still has to be parsed before the summary.
        $tail = $null
        while ($script:Queue.TryDequeue([ref]$tail)) { Read-InstallerLine $tail }

        Complete-Install
    }
})
$timer.Start()

# ---------------------------------------------------------------------------------
# Options dialog
# ---------------------------------------------------------------------------------
$optionsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Options" Height="560" Width="620" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" Background="#0D0D0F" FontFamily="Segoe UI">
  <Grid Margin="24">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <TextBlock Grid.Row="0" Text="Options" Foreground="#EAEAEE" FontSize="21" FontWeight="SemiBold" Margin="0,0,0,18"/>

    <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
      <StackPanel>
        <TextBlock Text="Game folder" Foreground="#EAEAEE" FontSize="13.5" FontWeight="SemiBold"/>
        <TextBlock Text="Leave blank to detect Steam, Epic and GOG automatically." Foreground="#8B8B95" FontSize="11.5" Margin="0,2,0,7"/>
        <Grid Margin="0,0,0,18">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBox x:Name="TxtPaks" Grid.Column="0" Background="#16161A" Foreground="#EAEAEE"
                   BorderBrush="#2A2A31" BorderThickness="1" Padding="8,7" FontSize="12.5" VerticalContentAlignment="Center"/>
          <Button x:Name="BtnBrowsePaks" Grid.Column="1" Content="Browse..." Margin="8,0,0,0"
                  Background="#1E1E23" Foreground="#EAEAEE" BorderBrush="#2A2A31" BorderThickness="1" Padding="14,7"/>
        </Grid>

        <TextBlock Text="Compiler jobs" Foreground="#EAEAEE" FontSize="13.5" FontWeight="SemiBold"/>
        <TextBlock Text="0 = pick automatically from your cores and memory. Only change this if the build is using too much of your PC." Foreground="#8B8B95" FontSize="11.5" TextWrapping="Wrap" Margin="0,2,0,7"/>
        <TextBox x:Name="TxtJobs" Width="90" HorizontalAlignment="Left" Background="#16161A" Foreground="#EAEAEE"
                 BorderBrush="#2A2A31" BorderThickness="1" Padding="8,7" FontSize="12.5" Margin="0,0,0,20"/>

        <TextBlock Text="What to do" Foreground="#EAEAEE" FontSize="13.5" FontWeight="SemiBold" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkRepair" Content="Clean up leftovers from a previous attempt" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkSkipBuild" Content="Set everything up but do not compile yet" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkSkipPlugins" Content="Do not install or update the modding plugins" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkForceAr" Content="Re-read the asset list (do this after the game updates)" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkFModel" Content="Point FModel at DDS2 (changes a setting shared with other games)" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkFetch" Content="Download FModel and retoc if they are missing" Foreground="#EAEAEE" Margin="0,0,0,9"/>
        <CheckBox x:Name="ChkPull" Content="Also extract loose asset copies (slow, tens of GB, not needed to mod)" Foreground="#EAEAEE" Margin="0,0,0,9"/>
      </StackPanel>
    </ScrollViewer>

    <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="BtnCancel" Content="Cancel" Width="96" Margin="0,0,8,0"
              Background="#1E1E23" Foreground="#EAEAEE" BorderBrush="#2A2A31" BorderThickness="1" Padding="0,8"/>
      <Button x:Name="BtnSave" Content="Save" Width="96"
              Background="#7C5CFF" Foreground="White" BorderThickness="0" Padding="0,8" FontWeight="SemiBold"/>
    </StackPanel>
  </Grid>
</Window>
'@

$setupXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Setup and GitHub access" Height="560" Width="660" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" Background="#0D0D0F" FontFamily="Segoe UI">
  <Grid Margin="24">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0" Margin="0,0,0,16">
      <TextBlock Text="Setup and GitHub access" Foreground="#EAEAEE" FontSize="21" FontWeight="SemiBold"/>
      <TextBlock x:Name="SetupIntro" Foreground="#8B8B95" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
    </StackPanel>

    <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
      <StackPanel x:Name="ChecklistHost"/>
    </ScrollViewer>

    <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
      <Button x:Name="BtnRefresh" Content="Refresh" Width="110" Margin="0,0,8,0"
              Background="#7C5CFF" Foreground="White" BorderThickness="0" Padding="0,9" FontWeight="SemiBold"/>
      <Button x:Name="BtnSkip" Content="Continue anyway" Width="150"
              Background="#1E1E23" Foreground="#EAEAEE" BorderBrush="#2A2A31" BorderThickness="1" Padding="0,9"/>
    </StackPanel>
  </Grid>
</Window>
'@

$githubXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Connecting GitHub to Epic" Height="650" Width="700" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" Background="#0D0D0F" FontFamily="Segoe UI">
  <Grid Margin="24">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0">
      <TextBlock Text="Connecting GitHub to Epic" Foreground="#EAEAEE" FontSize="21" FontWeight="SemiBold"/>
      <TextBlock Foreground="#8B8B95" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"
                 Text="Free, and about two minutes. You only need this to check for newer ENGINE builds - the SDK works fine without it."/>
    </StackPanel>

    <Border Grid.Row="1" Margin="0,14,0,14" CornerRadius="6" Padding="14,11"
            Background="#16161A" BorderBrush="#2A2A31" BorderThickness="1">
      <StackPanel Orientation="Horizontal">
        <Ellipse x:Name="StateDot" Width="10" Height="10" VerticalAlignment="Center" Margin="0,0,10,0"/>
        <StackPanel>
          <TextBlock x:Name="StateTitle" Foreground="#EAEAEE" FontSize="13.5" FontWeight="SemiBold"/>
          <TextBlock x:Name="StateDetail" Foreground="#8B8B95" FontSize="11.5" TextWrapping="Wrap" Margin="0,2,0,0"/>
        </StackPanel>
      </StackPanel>
    </Border>

    <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto">
      <StackPanel x:Name="StepHost"/>
    </ScrollViewer>

    <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
      <Button x:Name="BtnRecheck" Content="Check again" Width="120" Margin="0,0,8,0"
              Background="#7C5CFF" Foreground="White" BorderThickness="0" Padding="0,9" FontWeight="SemiBold"/>
      <Button x:Name="BtnClose" Content="Close" Width="100"
              Background="#1E1E23" Foreground="#EAEAEE" BorderBrush="#2A2A31" BorderThickness="1" Padding="0,9"/>
    </StackPanel>
  </Grid>
</Window>
'@

function Show-GitHubWalkthrough {
    <#
      An illustrated walkthrough of linking GitHub to Epic.

      Drawn here rather than shipped as screenshots, deliberately. Screenshots of Epic's
      pages would need capturing from an account that is NOT yet connected - a state that
      is awkward to reach once you are - and they rot the moment Epic restyles the page,
      at which point they actively mislead. Naming the page and the control, and linking
      straight to it, survives a redesign.

      The status banner reads live, so the reader is told which step they are actually on
      instead of working it out.
    #>
    $reader = New-Object System.Xml.XmlNodeReader ([xml]$githubXaml)
    $dialog = [Windows.Markup.XamlReader]::Load($reader)
    try { if ($window.IsVisible) { $dialog.Owner = $window } } catch { }

    $stepHost = $dialog.FindName('StepHost')

    function Add-Step {
        param([int]$Number, [string]$Title, [string]$Body, [string]$Emphasis, [string]$LinkText, [string]$Url)

        $card = New-Object Windows.Controls.Border
        $card.Background = New-Brush '#16161A'
        $card.BorderBrush = New-Brush '#2A2A31'
        $card.BorderThickness = 1
        $card.CornerRadius = 6
        $card.Padding = '16,14'
        $card.Margin = '0,0,0,10'

        $grid = New-Object Windows.Controls.Grid
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = 'Auto' }))
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = '*' }))

        # Numbered disc, so the order is unmistakable at a glance.
        $badge = New-Object Windows.Controls.Border
        $badge.Width = 30; $badge.Height = 30
        $badge.CornerRadius = 15
        $badge.Background = New-Brush '#7C5CFF'
        $badge.VerticalAlignment = 'Top'
        $badge.Margin = '0,0,14,0'
        $num = New-Object Windows.Controls.TextBlock
        $num.Text = "$Number"; $num.Foreground = [Windows.Media.Brushes]::White
        $num.FontWeight = 'Bold'; $num.FontSize = 14
        $num.HorizontalAlignment = 'Center'; $num.VerticalAlignment = 'Center'
        $badge.Child = $num
        [Windows.Controls.Grid]::SetColumn($badge, 0)
        [void]$grid.Children.Add($badge)

        $col = New-Object Windows.Controls.StackPanel
        [Windows.Controls.Grid]::SetColumn($col, 1)

        $t = New-Object Windows.Controls.TextBlock
        $t.Text = $Title; $t.Foreground = New-Brush '#EAEAEE'; $t.FontSize = 14; $t.FontWeight = 'SemiBold'
        [void]$col.Children.Add($t)

        $b = New-Object Windows.Controls.TextBlock
        $b.Text = $Body; $b.Foreground = New-Brush '#8B8B95'; $b.FontSize = 12.5
        $b.TextWrapping = 'Wrap'; $b.Margin = '0,5,0,0'; $b.LineHeight = 18
        [void]$col.Children.Add($b)

        if ($Emphasis) {
            $e = New-Object Windows.Controls.Border
            $e.Background = New-Brush '#2C2415'
            $e.BorderBrush = New-Brush '#E3B341'
            $e.BorderThickness = '3,0,0,0'
            $e.Padding = '10,7'
            $e.Margin = '0,9,0,0'
            $et = New-Object Windows.Controls.TextBlock
            $et.Text = $Emphasis; $et.Foreground = New-Brush '#E3B341'
            $et.FontSize = 12; $et.TextWrapping = 'Wrap'
            $e.Child = $et
            [void]$col.Children.Add($e)
        }

        if ($Url) {
            $btn = New-Object Windows.Controls.Button
            $btn.Content = $LinkText
            $btn.HorizontalAlignment = 'Left'
            $btn.Margin = '0,10,0,0'
            $btn.Padding = '14,7'
            $btn.Background = New-Brush '#1E1E23'
            $btn.Foreground = New-Brush '#58A6FF'
            $btn.BorderBrush = New-Brush '#284A73'
            $btn.BorderThickness = 1
            $btn.Cursor = 'Hand'
            $btn.Tag = $Url
            $btn.Add_Click({ Start-External -Target $this.Tag -Label 'the page' | Out-Null })
            [void]$col.Children.Add($btn)
        }

        [void]$grid.Children.Add($col)
        $card.Child = $grid
        [void]$stepHost.Children.Add($card)
    }

    function Refresh-State {
        $stepHost.Children.Clear()

        $access = $null
        try { $access = Test-EngineRepoAccess -RepoUrl $script:EngineRepoUrl } catch { }

        if ($access -and $access.HasAccess) {
            $dialog.FindName('StateDot').Fill = New-Brush '#3FB950'
            $dialog.FindName('StateTitle').Text = 'Connected'
            $dialog.FindName('StateDetail').Text = 'Your GitHub account can already see the engine repository. Nothing to do here.'
        }
        elseif ($access -and $access.Reason -eq 'Offline') {
            $dialog.FindName('StateDot').Fill = New-Brush '#E3B341'
            $dialog.FindName('StateTitle').Text = 'No network'
            $dialog.FindName('StateDetail').Text = 'Cannot check right now. Reconnect and press Check again.'
        }
        elseif ($access -and $access.Reason -eq 'NoGit') {
            $dialog.FindName('StateDot').Fill = New-Brush '#E3B341'
            $dialog.FindName('StateTitle').Text = 'Git is not installed'
            $dialog.FindName('StateDetail').Text = 'Install Git first - the Setup window has a button for it.'
        }
        else {
            $dialog.FindName('StateDot').Fill = New-Brush '#F85149'
            $dialog.FindName('StateTitle').Text = 'Not connected yet'
            $dialog.FindName('StateDetail').Text = 'Follow the three steps below, then press Check again.'
        }

        # Epic's own six steps, with their literal control names. Wording follows their
        # page so what is on screen matches what is written here.
        Add-Step -Number 1 -Title 'Get a GitHub account' `
            -Body 'If you do not already have one, sign up. It is free.' `
            -LinkText 'Open GitHub' -Url 'https://github.com/signup'

        Add-Step -Number 2 -Title 'Open your Unreal Engine account dashboard' `
            -Body 'Sign in to UnrealEngine.com with your verified Epic Games account. Click your username in the top right, then choose "Account" from the drop-down.' `
            -LinkText 'Open UnrealEngine.com' -Url 'https://www.unrealengine.com/ue-on-github'

        Add-Step -Number 3 -Title 'Connect GitHub' `
            -Body 'In the dashboard sidebar select the "APPS & ACCOUNTS" tab. Choose the "Accounts" tab, then press "Connect" underneath the GitHub icon.' `
            -LinkText $null -Url $null

        Add-Step -Number 4 -Title 'Link the accounts' `
            -Body 'If you have not signed the Unreal Engine EULA yet, read it, tick the check box, then press "Link Account". If you are signed out of GitHub it will send you there to sign in first.' `
            -LinkText $null -Url $null

        Add-Step -Number 5 -Title 'Authorize' `
            -Body 'GitHub asks you to approve the connection. Press the green "Authorize EpicGames" button.' `
            -LinkText $null -Url $null

        Add-Step -Number 6 -Title 'Accept the invitation to @EpicGames' `
            -Body 'GitHub emails you an invitation to join the @EpicGames organisation. Press "Join @EpicGames" in that email to finish linking. You can also accept it from your GitHub organisations page.' `
            -Emphasis ("This is the step almost everyone misses, and it EXPIRES AFTER SEVEN DAYS. If access still does not work, it is nearly always this invitation sitting unaccepted.`n`nGetting a 404? Make sure you are signed in to GitHub as the same account you linked.") `
            -LinkText 'Open my GitHub organisations' -Url 'https://github.com/settings/organizations'

        Add-Step -Number 7 -Title 'Come back and press Check again' `
            -Body 'The installer re-tests access straight against the engine repository, so you get a plain yes or no instead of guessing whether it worked.' `
            -LinkText $null -Url $null
    }

    Refresh-State
    $dialog.FindName('BtnRecheck').Add_Click({ Refresh-State })
    $dialog.FindName('BtnClose').Add_Click({ $dialog.Close() })
    [void]$dialog.ShowDialog()
}

function Show-SetupChecklist {
    <#
      First-run guidance for someone who downloaded the installer and has nothing else
      set up yet. Every row states what is missing, why it matters, and has the button
      that fixes it - then Refresh re-checks.

      "Continue anyway" is always available. None of these are hard requirements: the
      installer degrades on its own, and blocking someone out of their own tool because a
      check failed would be worse than the checks not existing.
    #>
    $reader = New-Object System.Xml.XmlNodeReader ([xml]$setupXaml)
    $dialog = [Windows.Markup.XamlReader]::Load($reader)

    # Owner can only be set once the owner has actually been shown - WPF throws
    # "Cannot set Owner property to a Window that has not been shown previously"
    # otherwise. This runs from the main window's Loaded event so it normally has been,
    # but guard it rather than depend on call order.
    try { if ($window.IsVisible) { $dialog.Owner = $window } } catch { }

    $host_ = $dialog.FindName('ChecklistHost')
    $intro = $dialog.FindName('SetupIntro')
    $intro.Text = 'These are checked every time you press Refresh. Nothing here is mandatory - you can continue without them and the installer will do what it can.'

    function Add-Row {
        param([bool]$Ok, [string]$Title, [string]$Detail, [string]$ButtonText, [scriptblock]$Action)

        $border = New-Object Windows.Controls.Border
        $border.Background = New-Brush '#16161A'
        $border.BorderBrush = New-Brush $(if ($Ok) { '#2E5B33' } else { '#4A3A18' })
        $border.BorderThickness = 1
        $border.CornerRadius = 6
        $border.Padding = '14,12'
        $border.Margin = '0,0,0,10'

        $grid = New-Object Windows.Controls.Grid
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = 'Auto' }))
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = '*' }))
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = 'Auto' }))

        $tick = New-Object Windows.Controls.TextBlock
        $tick.Text = $(if ($Ok) { 'OK' } else { '!' })
        $tick.Foreground = New-Brush $(if ($Ok) { '#5FBF6A' } else { '#E3B341' })
        $tick.FontWeight = 'Bold'
        $tick.FontFamily = 'Consolas'
        $tick.Width = 32
        $tick.VerticalAlignment = 'Center'
        [Windows.Controls.Grid]::SetColumn($tick, 0)
        [void]$grid.Children.Add($tick)

        $text = New-Object Windows.Controls.StackPanel
        $t1 = New-Object Windows.Controls.TextBlock
        $t1.Text = $Title; $t1.Foreground = New-Brush '#EAEAEE'; $t1.FontSize = 13.5; $t1.FontWeight = 'SemiBold'
        $t2 = New-Object Windows.Controls.TextBlock
        $t2.Text = $Detail; $t2.Foreground = New-Brush '#8B8B95'; $t2.FontSize = 11.5
        $t2.TextWrapping = 'Wrap'; $t2.Margin = '0,3,10,0'
        [void]$text.Children.Add($t1); [void]$text.Children.Add($t2)
        [Windows.Controls.Grid]::SetColumn($text, 1)
        [void]$grid.Children.Add($text)

        if ($ButtonText) {
            $btn = New-Object Windows.Controls.Button
            $btn.Content = $ButtonText
            $btn.MinWidth = 120
            $btn.Padding = '12,7'
            $btn.VerticalAlignment = 'Center'
            $btn.Background = New-Brush '#1E1E23'
            $btn.Foreground = New-Brush '#EAEAEE'
            $btn.BorderBrush = New-Brush '#2A2A31'
            $btn.BorderThickness = 1
            $btn.Cursor = 'Hand'
            $btn.Add_Click($Action)
            [Windows.Controls.Grid]::SetColumn($btn, 2)
            [void]$grid.Children.Add($btn)
        }

        $border.Child = $grid
        [void]$host_.Children.Add($border)
    }

    function Build-Checklist {
        $host_.Children.Clear()

        # 1. git
        $git = Get-GitInfo
        Add-Row -Ok $git.Found -Title 'Git' `
            -Detail $(if ($git.Found) { $git.Version } else { 'Needed to fetch the modding plugins and to keep this installer up to date.' }) `
            -ButtonText $(if ($git.Found) { $null } else { 'Install Git' }) `
            -Action {
                Add-Log 'Installing Git via winget...' 'info'
                Start-External -Target 'winget' -Arguments 'install --id Git.Git -e --source winget --accept-package-agreements --accept-source-agreements' -Label 'the Git installer' | Out-Null
                [Windows.Forms.MessageBox]::Show('Git is installing in a separate window. When it finishes, press Refresh.', 'Installing Git', 'OK', 'Information') | Out-Null
            }

        # 2. Unreal Engine group access
        $access = $null
        if ($git.Found) {
            try { $access = Test-EngineRepoAccess -RepoUrl $script:EngineRepoUrl } catch { }
        }
        $hasAccess = ($access -and $access.HasAccess)
        Add-Row -Ok $hasAccess -Title 'Unreal Engine GitHub access' `
            -Detail $(if ($hasAccess) { 'Your account can see the engine repository.' }
                      else { 'Needed to download the ENGINE half of the SDK and to check for engine updates. Free, about two minutes: link your account, then ACCEPT THE INVITE - it is emailed to you and expires after seven days. (The game-project half is public and downloads either way.)' }) `
            -ButtonText $(if ($hasAccess) { $null } else { 'Show me how' }) `
            -Action {
                Show-GitHubWalkthrough
                Build-Checklist
            }

        # 3. the SDK itself
        $layout = Resolve-Layout
        $haveSdk = ($layout -and $layout.EngineRoot)
        Add-Row -Ok $haveSdk -Title 'The SDK (engine + project)' `
            -Detail $(if ($haveSdk) { "Found at $script:SdkRoot" }
                      else { "Not found in $script:SdkRoot. Either point at the folder you already extracted it into, or let the installer download it." }) `
            -ButtonText 'Change folder...' `
            -Action {
                $picker = New-Object System.Windows.Forms.FolderBrowserDialog
                $picker.Description = 'Select the folder you extracted the SDK into'
                $picker.SelectedPath = $script:SdkRoot
                if ($picker.ShowDialog() -eq 'OK') {
                    $script:SdkRoot = $picker.SelectedPath
                    Set-SubTitle
                    Build-Checklist
                }
            }

        # 3b. downloading it, for anyone who arrived with nothing but the installer.
        # Offered only when something is actually missing - a complete SDK has nothing
        # to fetch and the row would just be noise.
        if (-not $haveSdk) {
            $presence = $null
            try { $presence = Get-SdkPresence -SdkRoot $script:SdkRoot } catch { }
            $missing = @()
            if (-not $presence -or -not $presence.HasEngine)  { $missing += 'engine' }
            if (-not $presence -or -not $presence.HasProject) { $missing += 'game project' }

            Add-Row -Ok $false -Title 'Download the SDK' `
                -Detail "Fetches the $($missing -join ' and ') into $script:SdkRoot. The game project is a public repo and needs no account; the engine is a large download and needs the GitHub access above." `
                -ButtonText 'Download now' `
                -Action {
                    $dialog.Close()
                    Start-Install -Mode 'Download'
                }
        }

        # 4. self-updating copy - only worth offering once access exists
        $ctx = $null
        try { $ctx = Get-InstallerGitContext -InstallerRoot $InstallerRoot } catch { }
        $isTracked = ($ctx -and $ctx.IsGit)
        if (-not $isTracked) {
            Add-Row -Ok $false -Title 'Automatic installer updates' `
                -Detail $(if ($hasAccess) { 'This copy was downloaded rather than cloned, so it cannot update itself. Fetching a git-backed copy (about 30 MB) fixes that for good.' }
                          else { 'Needs Unreal Engine GitHub access first - see above.' }) `
                -ButtonText $(if ($hasAccess) { 'Set up auto-updates' } else { $null }) `
                -Action {
                    $newPath = Invoke-InstallerBootstrap -SdkRoot $script:SdkRoot -RepoUrl $script:EngineRepoUrl -Branch $script:EngineBranch
                    if ($newPath) {
                        $gui = Join-Path $newPath 'gui\Show-InstallerGui.ps1'
                        [Windows.Forms.MessageBox]::Show(
                            "Done. The installer now lives at:`n`n$newPath`n`nSwitching to it - use that one from now on. It will keep itself up to date.",
                            'Auto-updates enabled', 'OK', 'Information') | Out-Null
                        Start-Process powershell.exe -ArgumentList @(
                            '-NoProfile','-ExecutionPolicy','Bypass',
                            '-File', (Get-QuotedArg $gui), '-SdkRoot', (Get-QuotedArg $script:SdkRoot))
                        $dialog.Close(); $window.Close()
                    }
                    else {
                        [Windows.Forms.MessageBox]::Show('Could not set that up - see the log for why.', 'Auto-updates', 'OK', 'Warning') | Out-Null
                        Build-Checklist
                    }
                }
        }
    }

    Build-Checklist
    $dialog.FindName('BtnRefresh').Add_Click({ Build-Checklist })
    $dialog.FindName('BtnSkip').Add_Click({ $dialog.Close() })
    [void]$dialog.ShowDialog()
}

function Show-Options {
    $reader2 = New-Object System.Xml.XmlNodeReader ([xml]$optionsXaml)
    $dialog = [Windows.Markup.XamlReader]::Load($reader2)
    $dialog.Owner = $window

    $txtPaks = $dialog.FindName('TxtPaks')
    $txtJobs = $dialog.FindName('TxtJobs')
    $txtPaks.Text = $script:Options.PaksDirectory
    $txtJobs.Text = [string]$script:Options.Jobs

    $map = @{
        ChkRepair     = 'Repair'
        ChkSkipBuild  = 'SkipBuild'
        ChkSkipPlugins= 'SkipPlugins'
        ChkForceAr    = 'ForceAssetRegistry'
        ChkFModel     = 'ConfigureFModel'
        ChkFetch      = 'FetchTools'
        ChkPull       = 'PullAssets'
    }
    foreach ($key in $map.Keys) { $dialog.FindName($key).IsChecked = $script:Options[$map[$key]] }

    $dialog.FindName('BtnBrowsePaks').Add_Click({
        $picker = New-Object System.Windows.Forms.FolderBrowserDialog
        $picker.Description = "Select the game's Content\Paks folder"
        if ($picker.ShowDialog() -eq 'OK') { $txtPaks.Text = $picker.SelectedPath }
    })

    $dialog.FindName('BtnCancel').Add_Click({ $dialog.DialogResult = $false; $dialog.Close() })
    $dialog.FindName('BtnSave').Add_Click({
        $script:Options.PaksDirectory = $txtPaks.Text.Trim()
        $parsed = 0
        [int]::TryParse($txtJobs.Text.Trim(), [ref]$parsed) | Out-Null
        $script:Options.Jobs = $parsed
        foreach ($key in $map.Keys) { $script:Options[$map[$key]] = [bool]$dialog.FindName($key).IsChecked }
        $dialog.DialogResult = $true
        $dialog.Close()
    })

    [void]$dialog.ShowDialog()
}

# ---------------------------------------------------------------------------------
# Wiring
# ---------------------------------------------------------------------------------
$ui.BtnInstall.Add_Click({ Start-Install -Mode 'Install' })
$ui.BtnCheck.Add_Click({   Start-Install -Mode 'Check' })
$ui.BtnUpdate.Add_Click({  Start-Install -Mode 'Update' })
$ui.BtnRepair.Add_Click({  Start-Install -Mode 'Repair' })
$ui.BtnStop.Add_Click({    Stop-Install })
$ui.BtnSettings.Add_Click({ Show-Options })

# Reachable at any time, not just on first run - someone who skipped it, or who only
# later decides they want engine update checks, needs a way back to these instructions.
$ui.BtnGitHub.Add_Click({ Show-GitHubWalkthrough })

function Start-External {
    <#
      Launches a companion app. UseShellExecute is required for anything that is not a
      plain exe path (a URL, a .bat), and it is not the default on ProcessStartInfo.
    #>
    param([string]$Target, [string]$Arguments, [string]$WorkingDirectory, [string]$Label)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Target
        if ($Arguments)        { $psi.Arguments = $Arguments }
        if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
        $psi.UseShellExecute = $true
        [void][System.Diagnostics.Process]::Start($psi)
        Add-Log "Opened $Label." 'info'
        return $true
    }
    catch {
        Add-Log "Could not open ${Label}: $($_.Exception.Message)" 'warn'
        return $false
    }
}

$ui.BtnOpenEditor.Add_Click({
    # Prefer the launcher the installer generated - it targets the editor executable
    # directly and so cannot be hijacked by whichever engine owns the .uproject association.
    $launcher = $null
    if ($script:ResolvedProject) { $launcher = Join-Path $script:ResolvedProject 'Launch_CookedEditor.bat' }

    if ($launcher -and (Test-Path -LiteralPath $launcher)) {
        Start-External -Target $launcher -WorkingDirectory $script:ResolvedProject -Label 'the Unreal editor' | Out-Null
        Add-Log 'First launch is slow while shaders compile - that is normal.' 'detail'
        return
    }
    if ($script:ResolvedEngine -and $script:ResolvedProject) {
        $exe = Join-Path $script:ResolvedEngine 'Engine\Binaries\Win64\UnrealEditor.exe'
        $uproject = Join-Path $script:ResolvedProject 'DrugDealerSimulator2.uproject'
        if ((Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $uproject)) {
            Start-External -Target $exe -Arguments "`"$uproject`"" -Label 'the Unreal editor' | Out-Null
            return
        }
    }
    Add-Log 'No editor to open yet - run "Set up my SDK" first.' 'warn'
})

$ui.BtnOpenBlender.Add_Click({
    try {
        Import-Module (Join-Path $InstallerRoot 'modules\Sdk.Environment.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $blenders = @(Get-BlenderInstalls)
    }
    catch { $blenders = @() }

    if ($blenders.Count -eq 0) {
        Add-Log 'Blender is not installed - opening the download page.' 'warn'
        Start-External -Target 'https://www.blender.org/download/' -Label 'the Blender download page' | Out-Null
        return
    }
    # Newest first, which is what Get-BlenderInstalls returns.
    $pick = $blenders[0]
    Start-External -Target $pick.Exe -Label "Blender $($pick.Version)" | Out-Null
    if ($pick.AddonDir -and (Test-Path -LiteralPath (Join-Path $pick.AddonDir 'MifBlender'))) {
        Add-Log 'MifBlender addon is installed - enable it in Edit > Preferences > Add-ons.' 'detail'
    }
    else {
        Add-Log 'MifBlender addon is not installed for this Blender - run "Set up my SDK".' 'detail'
    }
})

# Brando's DDS2 Mod Manager - the companion tool to this installer. Kept as a link, not a bundle:
# the two stay separate programs (this one is PowerShell/WPF, his is C# .NET 10).
$script:ModManagerUrl = 'https://www.nexusmods.com/drugdealersimulator2/mods/118'
function Find-ModManager {
    <#
      Looks for an installed DDS2 Mod Manager before falling back to its download page.
      Sending someone to a web page for an app they already have is a small thing, but
      it is the difference between a launcher and a bookmark.
    #>
    $names = @('DDS2ModManager.exe', 'DDS2 Mod Manager.exe')
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\DDS2ModManager'),
        (Join-Path $env:LOCALAPPDATA 'DDS2ModManager'),
        (Join-Path $env:ProgramFiles 'DDS2 Mod Manager'),
        (Join-Path ${env:ProgramFiles(x86)} 'DDS2 Mod Manager'),
        (Join-Path $script:SdkRoot 'Tools\DDS2ModManager')
    )
    foreach ($root in $roots) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        foreach ($name in $names) {
            $probe = Join-Path $root $name
            if (Test-Path -LiteralPath $probe) { return $probe }
        }
    }
    foreach ($name in $names) {
        $onPath = Get-Command $name -ErrorAction SilentlyContinue
        if ($onPath) { return $onPath.Source }
    }
    return $null
}

$ui.BtnModManager.Add_Click({
    $installed = Find-ModManager
    if ($installed) {
        Start-External -Target $installed -WorkingDirectory (Split-Path -Parent $installed) -Label 'the DDS2 Mod Manager' | Out-Null
        return
    }
    Add-Log 'Mod Manager not installed here - opening its download page.' 'info'
    try {
        # UseShellExecute is required for a URL; it is NOT the default on .NET Core's ProcessStartInfo.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName        = $script:ModManagerUrl
        $psi.UseShellExecute = $true
        [void][System.Diagnostics.Process]::Start($psi)
        Add-Log "Opened the DDS2 Mod Manager page in your browser." 'info'
    }
    catch {
        # Never let a dead browser handler kill the installer - show the URL so it can be copied.
        Add-Log "Could not open a browser. The Mod Manager page is: $($script:ModManagerUrl)" 'warn'
        try {
            [System.Windows.MessageBox]::Show(
                "Could not open your browser automatically.`n`nDDS2 Mod Manager:`n$($script:ModManagerUrl)",
                'DDS2 Mod Manager', 'OK', 'Information') | Out-Null
        } catch { }
    }
})

$ui.BtnFolder.Add_Click({
    $picker = New-Object System.Windows.Forms.FolderBrowserDialog
    $picker.Description = 'Select the folder you extracted the SDK into (or the engine or project folder - either works)'
    $picker.SelectedPath = $script:SdkRoot
    if ($picker.ShowDialog() -ne 'OK') { return }

    $picked = $picker.SelectedPath

    # Accept the engine folder or the project folder as well as the root. "The folder you
    # extracted the SDK into" is unambiguous only to whoever wrote the archive; from the
    # outside, the project folder is the obvious answer, and being told it is wrong when
    # it plainly contains the project is worse than just handling it.
    $isProject = Test-Path -LiteralPath (Join-Path $picked 'DrugDealerSimulator2.uproject')
    $isEngine  = Test-Path -LiteralPath (Join-Path $picked 'Engine\Binaries\Win64\UnrealEditor.exe')
    if ($isProject -or $isEngine) {
        $parent = Split-Path -Parent $picked
        if ($parent -and (Test-Path -LiteralPath $parent)) {
            $what = if ($isProject) { 'project' } else { 'engine' }
            Add-Log "That is the $what folder - using its parent as the SDK folder." 'info'
            Add-Log "  $parent" 'detail'
            $picked = $parent
        }
    }

    $script:SdkRoot = $picked
    Set-SubTitle
})

$ui.StepList.Add_SelectionChanged({
    $selected = $ui.StepList.SelectedItem
    if (-not $selected) { return }
    $entry = $StepCatalogue | Where-Object { $_.N -eq $selected.Number } | Select-Object -First 1
    $ui.SummaryPane.Visibility = 'Collapsed'
    $ui.DetailPane.Visibility = 'Visible'
    $ui.DetailTitle.Text = $selected.Name
    if ($entry) { $ui.DetailBody.Text = $entry.Body }
})

$ui.BtnToggleLog.Add_Click({
    if ($ui.LogPanel.Visibility -eq 'Visible') {
        $ui.LogPanel.Visibility = 'Collapsed'
        $ui.BtnToggleLog.Content = 'Show log'
    }
    else {
        $ui.LogPanel.Visibility = 'Visible'
        $ui.BtnToggleLog.Content = 'Hide log'
    }
})

$ui.BtnSaveLog.Add_Click({
    $save = New-Object System.Windows.Forms.SaveFileDialog
    $save.Filter = 'Log files (*.log)|*.log|All files (*.*)|*.*'
    $save.FileName = 'dds2-sdk-install.log'
    if ($save.ShowDialog() -eq 'OK') {
        ($LogLines | ForEach-Object { $_.Text }) | Set-Content -LiteralPath $save.FileName -Encoding UTF8
        $ui.StatusLine.Text = "Log saved to $($save.FileName)"
    }
})

$window.Add_Closing({
    if ($script:Proc -and -not $script:Proc.HasExited) {
        $answer = [Windows.Forms.MessageBox]::Show('Setup is still running. Stop it and close?',
            'DDS2 SDK Installer', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { $_.Cancel = $true; return }
        Stop-Install
    }
    $timer.Stop()
})

function Get-Dds2Icon {
    <#
      Window and taskbar icon.

      Nothing is shipped for this. The game's own icon is pulled out of the copy of DDS2
      the user already owns, which is the same principle the asset registry follows -
      the SDK carries no game assets, it recovers what it needs from your install.

      Order: a dds2.ico someone dropped next to this script, then the game executable,
      then Steam's cached library logo. Any failure just leaves the default, because an
      icon is never worth failing a launch over.
    #>
    param([string]$GuiRoot)

    $local = Join-Path $GuiRoot 'dds2.ico'
    if (Test-Path -LiteralPath $local) {
        try {
            $image = New-Object System.Windows.Media.Imaging.BitmapImage
            $image.BeginInit()
            $image.UriSource = New-Object System.Uri $local
            $image.CacheOption = 'OnLoad'
            $image.EndInit()
            return $image
        }
        catch { }
    }

    # The game executable, located the same way the installer locates the paks.
    try {
        Import-Module (Join-Path (Split-Path -Parent $GuiRoot) 'modules\Sdk.Environment.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $detected = Find-GamePaksDirectory -SteamFolderName 'Drug Dealer Simulator 2' `
                                           -PaksRelativePath 'DrugDealerSimulator2\Content\Paks' `
                                           -SentinelPak 'pakchunk0-Windows.utoc'
        if ($detected.Found) {
            $exe = Join-Path $detected.GameRoot 'DrugDealerSimulator2.exe'
            if (Test-Path -LiteralPath $exe) {
                Add-Type -AssemblyName System.Drawing
                $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($exe)
                if ($icon) {
                    $source = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
                        $icon.Handle,
                        [System.Windows.Int32Rect]::Empty,
                        [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
                    $icon.Dispose()
                    return $source
                }
            }

            # Steam keeps library art per app id; logo.png is higher resolution than the
            # 32x32 the executable yields.
            foreach ($steamRoot in (Get-SteamLibraryPaths)) {
                $logo = Join-Path $steamRoot 'appcache\librarycache\1708850\logo.png'
                if (Test-Path -LiteralPath $logo) {
                    $image = New-Object System.Windows.Media.Imaging.BitmapImage
                    $image.BeginInit()
                    $image.UriSource = New-Object System.Uri $logo
                    $image.CacheOption = 'OnLoad'
                    $image.EndInit()
                    return $image
                }
            }
        }
    }
    catch { }

    return $null
}

$windowIcon = Get-Dds2Icon -GuiRoot $GuiRoot
if ($windowIcon) { $window.Icon = $windowIcon }

# The AppUserModelID is set at the top of this script, before the window is created -
# after creation it has no effect on the taskbar button.

# WindowStartupLocation="CenterScreen" picks whichever screen WPF considers current,
# which on a multi-monitor desk regularly means the installer opens on a display the
# user is not looking at. Place it on the primary screen explicitly, and shrink to fit
# if that screen is smaller than the default size.
$screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$dpi = 1.0
try {
    $source = [System.Windows.Interop.HwndSource]::FromVisual($window)
    if ($source -and $source.CompositionTarget) { $dpi = $source.CompositionTarget.TransformToDevice.M11 }
}
catch { }
if ($dpi -le 0) { $dpi = 1.0 }

$availableWidth  = $screen.Width / $dpi
$availableHeight = $screen.Height / $dpi
if ($window.Width  -gt $availableWidth  - 40) { $window.Width  = [Math]::Max(900, $availableWidth  - 40) }
if ($window.Height -gt $availableHeight - 40) { $window.Height = [Math]::Max(560, $availableHeight - 40) }
$window.WindowStartupLocation = 'Manual'
$window.Left = ($screen.Left / $dpi) + (($availableWidth  - $window.Width)  / 2)
$window.Top  = ($screen.Top  / $dpi) + (($availableHeight - $window.Height) / 2)

# Opening state: point at the first step so the right-hand panel is never blank.
$ui.StepList.SelectedIndex = 0
$ui.DetailTitle.Text = $StepCatalogue[0].Name
$ui.DetailBody.Text = $StepCatalogue[0].Body
$ui.StatusLine.Text = 'Press "Set up my SDK" when you are ready. "Preview changes" shows what would happen without touching anything.'
$script:InstallerVersion = 'dev'
try {
    $cfg = (Get-Content -LiteralPath $ConfigPath -Raw) | ConvertFrom-Json
    if ($cfg.PSObject.Properties.Name -contains 'installer' -and $cfg.installer.version) {
        $script:InstallerVersion = $cfg.installer.version
    }
}
catch { }
# Repo details the checklist needs, read once from config.
$script:EngineRepoUrl = 'https://github.com/631Brando/UnrealEngine.git'
$script:EngineBranch  = 'BrandoCookedEditor-UE5.3.2'
try {
    $cfgRepo = (Get-Content -LiteralPath $ConfigPath -Raw) | ConvertFrom-Json
    if ($cfgRepo.sdk.engineRepo)   { $script:EngineRepoUrl = $cfgRepo.sdk.engineRepo }
    if ($cfgRepo.sdk.engineBranch) { $script:EngineBranch  = $cfgRepo.sdk.engineBranch }
}
catch { }

$script:InstallerRevision = $null
try {
    Import-Module (Join-Path $InstallerRoot 'modules\Sdk.SelfUpdate.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
    $script:InstallerRevision = Get-InstallerRevision -InstallerRoot $InstallerRoot
}
catch { }

# Version plus commit. The version alone cannot identify a build - several commits ship
# under one - and "-modified" says the running code does not match any commit at all,
# which is the first thing worth knowing about a bug report.
$stamp = "v$script:InstallerVersion"
if ($script:InstallerRevision) { $stamp += "  $($script:InstallerRevision.Display)" }
$ui.VersionText.Text = $stamp
$window.Title = "DDS2 SDK Installer  $stamp"

if ($script:InstallerRevision) {
    $tip = "Version $script:InstallerVersion`nCommit $($script:InstallerRevision.Sha)"
    if ($script:InstallerRevision.Date)    { $tip += " ($($script:InstallerRevision.Date))" }
    if ($script:InstallerRevision.Subject) { $tip += "`n$($script:InstallerRevision.Subject)" }
    if ($script:InstallerRevision.Dirty)   { $tip += "`n`nModified - the running code does not match this commit." }
    $ui.VersionChip.ToolTip = $tip
}

Add-Log "DDS2 SDK Installer $stamp ready." 'info'
if ($script:InstallerRevision -and $script:InstallerRevision.Subject) {
    Add-Log "  $($script:InstallerRevision.Subject)" 'detail'
}
Add-Log "SDK folder: $script:SdkRoot" 'detail'

# --- self-update ------------------------------------------------------------------
# Checked on launch. A fix that only reaches people who happen to re-pull by hand is
# not really shipped. Only modkit/installer is updated - HEAD does not move, and
# nothing outside it is touched, so opening this window cannot disturb a working repo.
try {
    Import-Module (Join-Path $InstallerRoot 'modules\Sdk.SelfUpdate.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
    $selfUpdate = Get-InstallerUpdateStatus -InstallerRoot $InstallerRoot

    if ($selfUpdate.Available) {
        $ui.VersionText.Text = "v$script:InstallerVersion  -  update available"
        $ui.VersionChip.BorderBrush = New-Brush '#7C5CFF'
        Add-Log "A newer installer is available - $($selfUpdate.Message)" 'warn'

        $subjects = @(Get-InstallerUpdateSummary -InstallerRoot $InstallerRoot -Status $selfUpdate)
        foreach ($s in $subjects) { Add-Log "  - $s" 'detail' }

        $body = "A newer version of this installer is available.`n`n"
        if ($subjects.Count -gt 0) { $body += (($subjects | ForEach-Object { "  - $_" }) -join "`n") + "`n`n" }
        $body += "Only the installer is updated - your engine, project and mods are not touched.`n`nUpdate and restart now?"

        if ([Windows.Forms.MessageBox]::Show($body, 'Installer update', 'YesNo', 'Information') -eq 'Yes') {
            if (Invoke-InstallerSelfUpdate -InstallerRoot $InstallerRoot -Status $selfUpdate) {
                # Relaunch the updated copy. -SdkRoot is carried across so the folder the
                # user already chose survives the restart.
                Start-Process powershell.exe -ArgumentList @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass',
                    '-File', (Get-QuotedArg $PSCommandPath), '-SdkRoot', (Get-QuotedArg $script:SdkRoot))
                $window.Close()
            }
        }
        else { Add-Log 'Update skipped - continuing on this version.' 'info' }
    }
    elseif ($selfUpdate.Message) { Add-Log "Installer: $($selfUpdate.Message)" 'detail' }
}
catch { Add-Log "Could not check for an installer update: $($_.Exception.Message)" 'detail' }

# Resolves the engine/project halves and reports a split layout. Safe here - every helper
# it needs is defined by this point.
Set-SubTitle

# First run, or a run where the basics are missing: show the checklist rather than a
# window full of buttons that will not work yet. Someone arriving from a mod site has no
# SDK, no git and no idea what any of this expects - a list of three things with a button
# each is a better first screen than a failure at step 2.
$needsSetup = $false
if (-not $script:ResolvedEngine) { $needsSetup = $true }
elseif ($script:EngineOutsideRoot) {
    # An engine found OUTSIDE the chosen folder is a guess, not a result - it is the same
    # ambiguity the console refuses under -Unattended. Extract the installer to Downloads
    # with an unrelated engine sitting elsewhere in Downloads and this is exactly how it
    # would silently adopt the wrong one. Treat it as "not set up" and let the user
    # confirm the folder.
    $needsSetup = $true
}
else {
    try { if (-not (Get-GitInfo).Found) { $needsSetup = $true } } catch { }
}
if ($needsSetup) {
    Add-Log 'Some prerequisites are missing - opening the getting-started checklist.' 'info'
    # Deferred to Loaded, not run inline. The dialog wants the main window as its Owner,
    # and WPF refuses that until the owner has been shown - which has not happened yet at
    # this point in the script. It also reads better: the installer appears, then the
    # checklist opens over it, rather than a lone dialog with nothing behind it.
    $window.Add_Loaded({ Show-SetupChecklist })
}

[void]$window.ShowDialog()


